package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"log/slog"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Starter starts a module action on a computer, as the server's own caller does for its reads and housekeeping
// (the wiring adapts jobs.Service.RunWinmod). Params is the action's JSON object, or nil.
type Starter func(ctx context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage) error

// Patching is what the gate asks of the patching service (EasyPatch): whether the computer's EasyPatch agent holds
// its restarts while a Hyper-V operation is open, and whether a restart is already scheduled for it.
type Patching interface {
	// HoldCapability says whether the device has a linked EasyPatch agent, and whether that agent lists the
	// capability hyperv-hold. An engine that cannot be asked answers linked with holds false.
	HoldCapability(ctx context.Context, device uuid.UUID) (linked, holds bool, err error)
	// RestartActive says whether an EasyPatch restart job is active for the device.
	RestartActive(ctx context.Context, device uuid.UUID) (bool, error)
}

// Service keeps the operation records.
type Service struct {
	db      *database.DB
	audit   *audit.Logger
	catalog *winmod.Catalog
	start   Starter
	patch   Patching
	log     *slog.Logger
	now     func() time.Time
}

// New returns the service. Starter starts the reads and housekeeping the watcher sends.
func New(db *database.DB, auditLog *audit.Logger, catalog *winmod.Catalog, start Starter, log *slog.Logger) *Service {
	return &Service{db: db, audit: auditLog, catalog: catalog, start: start, log: log, now: time.Now}
}

// SetPatching gives the service the patching side of the preflight. Without it the EasyPatch checks are skipped:
// a host with no EasyPatch agent has no engine restarts.
func (s *Service) SetPatching(p Patching) { s.patch = p }

// recordColumns are the columns of a record, with the device's name.
const recordColumns = `o.id, o.organization_id, o.site_id, o.device_id, d.name, o.peer_device_ids, o.kind, o.action, o.vm_id, o.vm_name,
	o.host_name, o.parts, o.steps, o.outputs, coalesce(o.safe_state, 'null'::jsonb), o.percent, o.state, o.epoch, o.hold, o.hold_started_at,
	o.last_progress_at, o.hold_released_by, o.created_by, o.created_by_label, o.created_at, o.job_id, o.run_id, o.winmod_job_ids,
	o.last_observed_at, o.settled_at, o.adopted, o.close_pending, o.detail, o.hold_stalled_seconds, o.hold_ceiling_seconds,
	o.hold_expiring_at, o.hold_long_at, o.revision, o.progress_hash, o.reread, o.reserved, o.close_epoch`

const recordFrom = ` FROM hyperv_operations o JOIN devices d ON d.id = o.device_id`

func scanRecord(row pgx.Row) (*Record, error) {
	var r Record
	err := row.Scan(&r.ID, &r.OrganizationID, &r.SiteID, &r.DeviceID, &r.DeviceName, &r.PeerDeviceIDs, &r.Kind, &r.Action, &r.VMID, &r.VMName,
		&r.HostName, &r.Parts, &r.Steps, &r.Outputs, &r.SafeState, &r.Percent, &r.State, &r.Epoch, &r.Hold, &r.HoldStartedAt,
		&r.LastProgressAt, &r.HoldReleasedBy, &r.CreatedBy, &r.CreatedByLabel, &r.CreatedAt, &r.JobID, &r.RunID, &r.WinmodJobIDs,
		&r.LastObservedAt, &r.SettledAt, &r.Adopted, &r.ClosePending, &r.Detail, &r.StalledSeconds, &r.CeilingSeconds,
		&r.HoldExpiringAt, &r.HoldLongAt, &r.Revision, &r.ProgressHash, &r.Reread, &r.Reserved, &r.CloseEpoch)
	if err != nil {
		return nil, err
	}
	r.Open = IsOpen(r.State)
	if r.PeerDeviceIDs == nil {
		r.PeerDeviceIDs = []uuid.UUID{}
	}
	return &r, nil
}

// Get reads one record the caller may see: the caller needs hyperv.view on the record's site.
func (s *Service) Get(ctx context.Context, c access.Caller, id uuid.UUID) (*Record, error) {
	var out *Record
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := scanRecord(tx.QueryRow(ctx, `SELECT `+recordColumns+recordFrom+` WHERE o.id = $1`, id))
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermHyperVView, rbac.Site(r.OrganizationID, r.SiteID)) {
			return apperr.NotFound()
		}
		out = r
		return nil
	})
	return out, err
}

// ListForDevice lists the operations where the device is the host or a peer: open ones first, then the most recent ended
// ones (at most limit).
func (s *Service) ListForDevice(ctx context.Context, c access.Caller, device uuid.UUID, limit int) ([]*Record, error) {
	if limit < 1 || limit > 200 {
		limit = 50
	}
	var out []*Record
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var org, site uuid.UUID
		if err := tx.QueryRow(ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, device).Scan(&org, &site); err != nil {
			return apperr.NotFound()
		}
		if !c.Can(rbac.PermHyperVView, rbac.Site(org, site)) {
			return apperr.NotFound()
		}
		rows, err := tx.Query(ctx, `SELECT `+recordColumns+recordFrom+`
			WHERE o.device_id = $1 OR $1 = ANY (o.peer_device_ids)
			ORDER BY (o.settled_at IS NULL) DESC, o.created_at DESC LIMIT $2`, device, limit)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			r, err := scanRecord(rows)
			if err != nil {
				return err
			}
			out = append(out, r)
		}
		return rows.Err()
	})
	if out == nil {
		out = []*Record{}
	}
	return out, err
}

// HeldDevices says which of the devices a live hold covers, for EasyPatch's restarts and the device header's badge.
func (s *Service) HeldDevices(ctx context.Context, ids []uuid.UUID) (map[uuid.UUID]bool, error) {
	held := map[uuid.UUID]bool{}
	err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d FROM (
			SELECT o.device_id AS d FROM hyperv_operations o WHERE o.hold AND o.settled_at IS NULL
			UNION SELECT unnest(o.peer_device_ids) FROM hyperv_operations o WHERE o.hold AND o.settled_at IS NULL) x WHERE d = ANY ($1)`, ids)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			held[id] = true
		}
		return rows.Err()
	})
	return held, err
}

// Held says whether a live hold covers the device.
func (s *Service) Held(ctx context.Context, device uuid.UUID) (bool, error) {
	m, err := s.HeldDevices(ctx, []uuid.UUID{device})
	return m[device], err
}

// system is the caller for what the server does on its own.
func system() access.Caller { return access.System("hyperv") }

func raw(v any) json.RawMessage {
	b, err := json.Marshal(v)
	if err != nil {
		return json.RawMessage("null")
	}
	return b
}

// auditOp writes the audit row of a change to a record, on its device.
func (s *Service) auditOp(ctx context.Context, tx pgx.Tx, actor audit.Actor, action string, r *Record, details map[string]any) error {
	d := map[string]any{"operation": r.ID.String(), "kind": r.Kind, "action": r.Action, "device": r.DeviceName}
	if r.VMName != nil {
		d["vm"] = *r.VMName
	}
	for k, v := range details {
		d[k] = v
	}
	events := []audit.Event{{Actor: actor, Action: action, Outcome: audit.Success, OrganizationID: r.OrganizationID, SiteID: r.SiteID,
		DeviceID: r.DeviceID, TargetType: "hyperv_operation", TargetID: r.ID.String(), Details: d}}
	// Audited on every device of the record.
	for _, peer := range r.PeerDeviceIDs {
		var site uuid.UUID
		if err := tx.QueryRow(ctx, `SELECT site_id FROM devices WHERE id = $1`, peer).Scan(&site); err == nil {
			events = append(events, audit.Event{Actor: actor, Action: action, Outcome: audit.Success, OrganizationID: r.OrganizationID, SiteID: site,
				DeviceID: peer, TargetType: "hyperv_operation", TargetID: r.ID.String(), Details: d})
		}
	}
	for _, e := range events {
		if err := s.audit.Write(ctx, tx, e); err != nil {
			return err
		}
	}
	return nil
}
