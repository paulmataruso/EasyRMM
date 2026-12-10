package hyperv

import (
	"context"
	"encoding/json"
	"errors"
	"slices"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Guests keeps the links between a host's virtual machines and EasyRMM computers.
type Guests struct {
	db    *database.DB
	audit *audit.Logger
	now   func() time.Time
}

// NewGuests returns the service.
func NewGuests(db *database.DB, auditLog *audit.Logger) *Guests {
	return &Guests{db: db, audit: auditLog, now: time.Now}
}

const guestColumns = `g.host_device_id, g.vm_id, g.organization_id, g.site_id, g.vm_name, g.state, g.bios_serial, g.bios_guid, g.macs, g.clustered,
	g.guest_device_id, g.link_state, g.link_basis, g.candidates, g.evidence, g.refused, g.decided_by, g.decided_at, g.seen_at`

func scanGuest(row pgx.Row) (*guestRow, error) {
	var r guestRow
	var ev []byte
	if err := row.Scan(&r.Host, &r.VM.ID, &r.Org, &r.Site, &r.VM.Name, &r.VM.State, &r.VM.Serial, &r.VM.GUID, &r.VM.MACs, &r.VM.Clustered,
		&r.Guest, &r.State, &r.Basis, &r.Candidates, &ev, &r.Refused, &r.DecidedBy, &r.DecidedAt, &r.SeenAt); err != nil {
		return nil, err
	}
	r.Evidence = map[string][]string{}
	_ = json.Unmarshal(ev, &r.Evidence)
	return &r, nil
}

// Record keeps what a host's successful inventory or VM list says. It runs in the transaction that records the result (the
// jobs service's result hook), so the links and the result are never apart. A result it cannot read changes nothing.
func (s *Guests) Record(ctx context.Context, tx pgx.Tx, action string, host, org, site uuid.UUID, data []byte) error {
	vms, whole := ParseGuestVMs(action, data)
	if vms == nil && !whole {
		return nil
	}
	now := s.now()
	old := map[string]*guestRow{}
	rows, err := tx.Query(ctx, `SELECT `+guestColumns+` FROM hyperv_guests g WHERE g.host_device_id = $1 FOR UPDATE`, host)
	if err != nil {
		return err
	}
	for rows.Next() {
		r, err := scanGuest(rows)
		if err != nil {
			rows.Close()
			return err
		}
		old[r.VM.ID] = r
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return err
	}
	var serials, macs []string
	for _, v := range vms {
		if v.Serial != "" {
			serials = append(serials, v.Serial)
		}
		macs = append(macs, v.MACs...)
	}
	matches, err := organizationMatches(ctx, tx, org, host, serials, macs)
	if err != nil {
		return err
	}
	taken, err := takenGuests(ctx, tx, org)
	if err != nil {
		return err
	}
	for _, v := range vms {
		o := old[v.ID]
		row := resolve(o, host, org, site, v, matches, taken, now)
		if o != nil && o.same(row) {
			continue
		}
		if err := writeGuest(ctx, tx, row, o != nil); err != nil {
			return err
		}
	}
	if whole {
		// A VM a whole inventory no longer lists, and no sighting for seven days: gone.
		_, err = tx.Exec(ctx, `DELETE FROM hyperv_guests WHERE host_device_id = $1 AND seen_at < $2 AND NOT (vm_id = ANY($3))`,
			host, now.Add(-seenPurge), vmIDs(vms))
	}
	return err
}

func vmIDs(vms []GuestVM) []string {
	ids := make([]string, 0, len(vms))
	for _, v := range vms {
		ids = append(ids, v.ID)
	}
	return ids
}

// organizationMatches reads the computers of the organization that show one of the serials or MACs. Their inventory is the
// guest's own report; the VM's serial is the host's. Neither decides anything: a match only proposes.
func organizationMatches(ctx context.Context, tx pgx.Tx, org, host uuid.UUID, serials, macs []string) ([]Match, error) {
	if len(serials) == 0 && len(macs) == 0 {
		return nil, nil
	}
	rows, err := tx.Query(ctx, `SELECT id, serial, macs FROM (
			SELECT d.id, upper(coalesce(di.data->'system'->>'serial', '')) AS serial,
				coalesce((SELECT array_agg(upper(regexp_replace(i->>'mac', '[^0-9A-Fa-f]', '', 'g')))
					FROM jsonb_array_elements(CASE WHEN jsonb_typeof(di.data->'interfaces') = 'array' THEN di.data->'interfaces' ELSE '[]'::jsonb END) i
					WHERE jsonb_typeof(i) = 'object'), '{}') AS macs
			FROM devices d JOIN device_inventory di ON di.device_id = d.id
			WHERE d.organization_id = $1 AND d.id <> $2) x
		WHERE serial = ANY($3) OR macs && $4`, org, host, serials, macs)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []Match
	for rows.Next() {
		var m Match
		if err := rows.Scan(&m.Device, &m.Serial, &m.MACs); err != nil {
			return nil, err
		}
		out = append(out, m)
	}
	return out, rows.Err()
}

func takenGuests(ctx context.Context, tx pgx.Tx, org uuid.UUID) (map[uuid.UUID]bool, error) {
	rows, err := tx.Query(ctx, `SELECT guest_device_id FROM hyperv_guests WHERE organization_id = $1 AND link_state = 'linked' AND guest_device_id IS NOT NULL`, org)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[uuid.UUID]bool{}
	for rows.Next() {
		var id uuid.UUID
		if err := rows.Scan(&id); err != nil {
			return nil, err
		}
		out[id] = true
	}
	return out, rows.Err()
}

func writeGuest(ctx context.Context, tx pgx.Tx, r guestRow, exists bool) error {
	ev, _ := json.Marshal(r.Evidence)
	if !exists {
		_, err := tx.Exec(ctx, `INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, vm_name, state, bios_serial, bios_guid, macs, clustered,
				guest_device_id, link_state, link_basis, candidates, evidence, refused, decided_by, decided_at, seen_at)
			VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10,$11,$12,$13,$14,$15,$16,$17,$18,$19)`,
			r.Host, r.VM.ID, r.Org, r.Site, r.VM.Name, r.VM.State, r.VM.Serial, r.VM.GUID, r.VM.MACs, r.VM.Clustered,
			r.Guest, r.State, r.Basis, r.Candidates, ev, r.Refused, r.DecidedBy, r.DecidedAt, r.SeenAt)
		return err
	}
	_, err := tx.Exec(ctx, `UPDATE hyperv_guests SET organization_id = $3, site_id = $4, vm_name = $5, state = $6, bios_serial = $7, bios_guid = $8, macs = $9,
			clustered = $10, guest_device_id = $11, link_state = $12, link_basis = $13, candidates = $14, evidence = $15, refused = $16,
			decided_by = $17, decided_at = $18, seen_at = $19
		WHERE host_device_id = $1 AND vm_id = $2`,
		r.Host, r.VM.ID, r.Org, r.Site, r.VM.Name, r.VM.State, r.VM.Serial, r.VM.GUID, r.VM.MACs, r.VM.Clustered,
		r.Guest, r.State, r.Basis, r.Candidates, ev, r.Refused, r.DecidedBy, r.DecidedAt, r.SeenAt)
	return err
}

// Decisions a person makes.
const (
	DecideLink   = "link"
	DecideRefuse = "refuse"
	DecideUnlink = "unlink"
)

// Decide records a person's answer to a proposal. Link and Not this device (refuse) name one of the row's candidates; unlink
// ends a link and, like refuse, is kept so the same computer is not proposed again. A link needs the step-up the caller passes.
func (s *Guests) Decide(ctx context.Context, c access.Caller, host uuid.UUID, vmID, decision string, guest uuid.UUID, stepUp func() error) error {
	vmID = normID(vmID)
	if !vmIDPattern.MatchString(vmID) {
		return apperr.NotFound()
	}
	if decision != DecideLink && decision != DecideRefuse && decision != DecideUnlink {
		return apperr.Invalid("decision", "Choose link, refuse or unlink.")
	}
	if c.Principal == nil && !c.IsSystem() {
		return apperr.Forbidden()
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := scanGuest(tx.QueryRow(ctx, `SELECT `+guestColumns+` FROM hyperv_guests g WHERE g.host_device_id = $1 AND g.vm_id = $2 FOR UPDATE`, host, vmID))
		if errors.Is(err, pgx.ErrNoRows) || err == nil && !s.canSeeRow(c, r) {
			return apperr.NotFound()
		}
		if err != nil {
			return err
		}
		if !c.Can(rbac.PermHyperVManage, rbac.Site(r.Org, r.Site)) {
			return apperr.Forbidden()
		}
		if decision == DecideUnlink {
			guest = uuid.Nil
			if r.Guest != nil && r.State == LinkLinked {
				guest = *r.Guest
			}
		}
		var name string
		if guest != uuid.Nil {
			vis, err := visibleDevices(ctx, tx, c, []uuid.UUID{guest})
			if err != nil {
				return err
			}
			d, ok := vis[guest]
			if !ok || d.Org != r.Org {
				return apperr.NotFound() // a computer the person cannot see, or of another organization, is not there
			}
			name = d.Name
		}
		switch decision {
		case DecideLink:
			if !slices.Contains(r.Candidates, guest) {
				return apperr.Invalid("guestDeviceId", "That computer is not proposed for this virtual machine.")
			}
			if err := stepUp(); err != nil {
				return err
			}
			r.Guest, r.State, r.Basis = &guest, LinkLinked, BasisOperator
			r.Refused = slices.DeleteFunc(r.Refused, func(u uuid.UUID) bool { return u == guest })
		case DecideRefuse:
			if !slices.Contains(r.Candidates, guest) {
				return apperr.Invalid("guestDeviceId", "That computer is not proposed for this virtual machine.")
			}
			r.Refused = append(r.Refused, guest)
			r.Candidates = slices.DeleteFunc(r.Candidates, func(u uuid.UUID) bool { return u == guest })
			delete(r.Evidence, guest.String())
			r.State = LinkRefused
			if len(r.Candidates) > 0 {
				r.State = LinkProposed
			}
		case DecideUnlink:
			if guest == uuid.Nil {
				return apperr.Conflict("not_linked", "This virtual machine is not linked to a computer.")
			}
			r.Refused = append(r.Refused, guest)
			r.Candidates = slices.DeleteFunc(r.Candidates, func(u uuid.UUID) bool { return u == guest })
			delete(r.Evidence, guest.String())
			r.Guest, r.Basis, r.State = nil, "", LinkRefused
			if len(r.Candidates) > 0 {
				r.State = LinkProposed
			}
		}
		now := s.now()
		by := c.Actor.ID
		r.DecidedAt = &now
		r.DecidedBy = nil
		if by != uuid.Nil && c.Principal != nil {
			r.DecidedBy = &by
		}
		if err := writeGuest(ctx, tx, *r, true); err != nil {
			if database.IsUniqueViolation(err) {
				return apperr.Conflict("guest_already_linked", "That computer is already linked to another virtual machine.")
			}
			return err
		}
		return s.auditDecision(ctx, tx, c, r, decision, guest, name)
	})
}

func (s *Guests) auditDecision(ctx context.Context, tx pgx.Tx, c access.Caller, r *guestRow, decision string, guest uuid.UUID, guestName string) error {
	action := map[string]string{DecideLink: AuditGuestLink, DecideRefuse: AuditGuestRefuse, DecideUnlink: AuditGuestUnlink}[decision]
	details := map[string]any{"vmId": r.VM.ID, "vm": r.VM.Name, "guestDevice": guest.String(), "guest": guestName, "basis": r.Basis}
	ev := audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: r.Org, SiteID: r.Site, DeviceID: r.Host,
		TargetType: "hyperv_vm", TargetID: r.VM.ID, Details: details}
	if err := s.audit.Write(ctx, tx, ev); err != nil {
		return err
	}
	if guest == uuid.Nil {
		return nil
	}
	// The same fact is on the computer's own history.
	var site uuid.UUID
	if err := tx.QueryRow(ctx, `SELECT site_id FROM devices WHERE id = $1`, guest).Scan(&site); err != nil {
		return err
	}
	ev.SiteID, ev.DeviceID = site, guest
	return s.audit.Write(ctx, tx, ev)
}

func normID(s string) string {
	b := []byte(s)
	for i, ch := range b {
		if ch >= 'A' && ch <= 'Z' {
			b[i] = ch + 32
		}
	}
	return string(b)
}

// canSeeRow says the person may see the VM's row: Hyper-V view at the host's site, and the host in the development scope.
func (s *Guests) canSeeRow(c access.Caller, r *guestRow) bool {
	return devscope.Allowed(r.Org) && c.Can(rbac.PermHyperVView, rbac.Site(r.Org, r.Site))
}

// devInfo is what a person sees of a computer.
type devInfo struct {
	ID, Org, Site  uuid.UUID
	Name, Platform string
}

// visibleDevices reads the computers the caller may see (their scope, device.view at the site, the development scope).
// A computer not in the answer is not there for this person, whatever the rows say.
func visibleDevices(ctx context.Context, tx pgx.Tx, c access.Caller, ids []uuid.UUID) (map[uuid.UUID]devInfo, error) {
	out := map[uuid.UUID]devInfo{}
	if len(ids) == 0 {
		return out, nil
	}
	rows, err := tx.Query(ctx, `SELECT id, organization_id, site_id, name, platform FROM devices WHERE id = ANY($1)`, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var d devInfo
		if err := rows.Scan(&d.ID, &d.Org, &d.Site, &d.Name, &d.Platform); err != nil {
			return nil, err
		}
		if devscope.Allowed(d.Org) && c.Can(rbac.PermDeviceView, rbac.Site(d.Org, d.Site)) {
			out[d.ID] = d
		}
	}
	return out, rows.Err()
}
