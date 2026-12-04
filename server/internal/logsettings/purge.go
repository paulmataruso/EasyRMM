package logsettings

import (
	"context"
	"errors"
	"log/slog"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/logstore"
)

// Store is what purging and usage need of the log store.
type Store interface {
	PurgeDevice(ctx context.Context, device uuid.UUID) (blocks, events int64, err error)
	PurgeDeviceIn(ctx context.Context, device, org uuid.UUID) (blocks, events int64, err error)
	PurgeScope(ctx context.Context, kind string, id uuid.UUID) (blocks, events int64, err error)
	Usage(ctx context.Context) ([]logstore.OrganizationUsage, error)
	State(ctx context.Context) logstore.SpaceState
	Ready() bool
}

// DeviceOrganization is the organization and site of a device, for the
// caller's permission check; not found where the device does not exist.
func (s *Service) DeviceOrganization(ctx context.Context, device uuid.UUID) (org, site uuid.UUID, name string, err error) {
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM devices WHERE id = $1`, device).Scan(&org, &site, &name)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, uuid.Nil, "", apperr.NotFound()
	}
	return org, site, name, err
}

// PurgeResult is what a purge deleted.
type PurgeResult struct {
	Blocks int64 `json:"blocks"`
	Events int64 `json:"events"`
}

// PurgeDevice deletes a device's collected logs from the store and audits it
// (logs.purged, with the counts). The caller has checked org.manage for the
// device's organization. Logs of a device that is gone are purged the same
// way, by its ID (they are orphaned until retention ends or a super
// administrator purges them).
func (s *Service) PurgeDevice(ctx context.Context, st Store, actor audit.Actor, device, org uuid.UUID, label string) (PurgeResult, error) {
	if st == nil || !st.Ready() {
		return PurgeResult{}, logstore.ErrUnavailable
	}
	blocks, events, err := st.PurgeDevice(ctx, device)
	if err != nil {
		return PurgeResult{}, err
	}
	err = s.audit.Record(ctx, audit.Event{Actor: actor, Action: "logs.purged", TargetType: "device", TargetID: device.String(),
		OrganizationID: org, DeviceID: device, Outcome: audit.Success,
		Details: map[string]any{"blocks": blocks, "events": events, "device": label}})
	return PurgeResult{Blocks: blocks, Events: events}, err
}

// OrganizationUsage is one organization's use of the store with its name and
// what is in effect for it. An orphaned organization is one the store holds
// logs of that the main database does not know (after a restore of the main
// database, say): nothing deletes its logs but their retention and a super
// administrator's purge, so that a wrong or restored main database never
// deletes logs by itself.
type OrganizationUsage struct {
	logstore.OrganizationUsage
	Name      string    `json:"name"`
	Effective Effective `json:"effective"`
	Orphaned  bool      `json:"orphaned"`
}

// Usage lists the organizations' use of the store, largest first, with the
// settings in effect for each; organizations that stored nothing are listed
// after, with zeros.
func (s *Service) Usage(ctx context.Context, st Store) ([]OrganizationUsage, error) {
	if st == nil || !st.Ready() {
		return nil, logstore.ErrUnavailable
	}
	used, err := st.Usage(ctx)
	if err != nil {
		return nil, err
	}
	byOrg := map[uuid.UUID]logstore.OrganizationUsage{}
	for _, u := range used {
		byOrg[u.Organization] = u
	}
	var out []OrganizationUsage
	err = s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		p, _, err := load(ctx, tx, nil)
		if err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT o.id, o.name, l.retention_days, l.mode, l.device_daily_bytes, l.organization_daily_bytes, l.share_percent
			FROM organizations o LEFT JOIN log_settings l ON l.organization_id = o.id ORDER BY o.name`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			var name string
			var v Values
			if err := rows.Scan(&id, &name, &v.RetentionDays, &v.Mode, &v.DeviceDailyBytes, &v.OrganizationDailyBytes, &v.SharePercent); err != nil {
				return err
			}
			u := byOrg[id]
			u.Organization = id
			delete(byOrg, id)
			out = append(out, OrganizationUsage{OrganizationUsage: u, Name: name, Effective: resolve(resolve(builtin(), p), v)})
		}
		if err := rows.Err(); err != nil {
			return err
		}
		// What is left in the store belongs to no organization the main database has.
		for _, u := range used {
			if _, orphan := byOrg[u.Organization]; orphan {
				out = append(out, OrganizationUsage{OrganizationUsage: u, Name: "Unknown organization (" + u.Organization.String()[:8] + ")", Effective: resolve(builtin(), Values{}), Orphaned: true})
			}
		}
		return nil
	})
	// Largest first.
	for i := 1; i < len(out); i++ {
		for j := i; j > 0 && out[j].Total > out[j-1].Total; j-- {
			out[j], out[j-1] = out[j-1], out[j]
		}
	}
	return out, err
}

// PurgeOrphaned deletes the logs of an organization the main database does not
// have, at a super administrator's request, and audits it. An organization it
// does have is refused: its logs go with its retention, or its own purge.
func (s *Service) PurgeOrphaned(ctx context.Context, st Store, actor audit.Actor, org uuid.UUID) (PurgeResult, error) {
	if st == nil || !st.Ready() {
		return PurgeResult{}, logstore.ErrUnavailable
	}
	var known bool
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM organizations WHERE id = $1)`, org).Scan(&known)
	}); err != nil {
		return PurgeResult{}, err
	}
	if known {
		return PurgeResult{}, apperr.Conflict("organization_exists", "That organization exists: its logs are not orphaned.")
	}
	blocks, events, err := st.PurgeScope(ctx, "organization", org)
	if err != nil {
		return PurgeResult{}, err
	}
	err = s.audit.Record(ctx, audit.Event{Actor: actor, Action: "logs.purged", TargetType: "organization", TargetID: org.String(),
		OrganizationID: org, Outcome: audit.Success, Details: map[string]any{"blocks": blocks, "events": events, "orphaned": true}})
	return PurgeResult{Blocks: blocks, Events: events}, err
}

// PurgeWait is how long after a deletion the worker waits before it purges the
// scope's logs, so that the transactions that were storing logs for it have
// ended (a computer of a deleted organization is gone, and its last batch has
// long been answered).
const PurgeWait = 10 * time.Minute

// RunPurges deletes, from the log store, the logs of the organizations and
// sites the main database deleted (log_purges, recorded by triggers in the
// deleting transaction), and audits each as logs.purged with its counts. It
// goes on until ctx ends; a store that is not there waits.
func (s *Service) RunPurges(ctx context.Context, st Store) {
	t := time.NewTicker(time.Minute)
	defer t.Stop()
	for {
		if err := s.PurgeDue(ctx, st); err != nil && ctx.Err() == nil && !errors.Is(err, logstore.ErrUnavailable) {
			slog.Warn("log purges: a pass failed", "error", err)
		}
		select {
		case <-ctx.Done():
			return
		case <-t.C:
		}
	}
}

// PurgeDue carries out the purges recorded more than PurgeWait ago, and the
// devices' purges that came due, each in a transaction of its own, and removes
// them once done.
func (s *Service) PurgeDue(ctx context.Context, st Store) error {
	if st == nil || !st.Ready() {
		return logstore.ErrUnavailable
	}
	if err := s.purgeDueDevices(ctx, st); err != nil {
		return err
	}
	for ctx.Err() == nil {
		done := false
		err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
			var id, scope uuid.UUID
			var kind, label string
			err := tx.QueryRow(ctx, `SELECT id, scope_kind, scope_id, scope_label FROM log_purges
				WHERE requested_at < now() - make_interval(secs => $1) ORDER BY requested_at LIMIT 1 FOR UPDATE SKIP LOCKED`, PurgeWait.Seconds()).
				Scan(&id, &kind, &scope, &label)
			if errors.Is(err, pgx.ErrNoRows) {
				return nil
			}
			if err != nil {
				return err
			}
			blocks, events, perr := st.PurgeScope(ctx, kind, scope)
			if perr != nil {
				// Left in place: the next pass tries again.
				return perr
			}
			ev := audit.Event{Actor: audit.SystemActor("log purges"), Action: "logs.purged", TargetType: kind, TargetID: scope.String(), Outcome: audit.Success,
				Details: map[string]any{"blocks": blocks, "events": events, "name": label, "deleted": true}}
			if kind == "organization" {
				ev.OrganizationID = scope
			} else {
				ev.SiteID = scope
			}
			if err := s.audit.Write(ctx, tx, ev); err != nil {
				return err
			}
			_, err = tx.Exec(ctx, `DELETE FROM log_purges WHERE id = $1`, id)
			done = err == nil
			return err
		})
		if err != nil || !done {
			return err
		}
	}
	return ctx.Err()
}
