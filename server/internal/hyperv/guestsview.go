package hyperv

import (
	"context"
	"slices"
	"strconv"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// DeviceRef names a computer.
type DeviceRef struct {
	ID   uuid.UUID `json:"id"`
	Name string    `json:"name"`
	// Platform is the computer's system ("windows", "linux"), for a client that offers Remote Desktop to Windows only.
	Platform string `json:"platform,omitempty"`
}

// Candidate is a computer proposed for a VM, with what it shares with it ("serial", "mac").
type Candidate struct {
	DeviceRef
	Evidence []string `json:"evidence"`
}

// GuestLink is one virtual machine and what is known of its EasyRMM computer. A computer the viewer may not see is absent: a
// link to it shows as no link, and a candidate they cannot see is not listed.
type GuestLink struct {
	HostID     uuid.UUID   `json:"hostId"`
	HostName   string      `json:"hostName"`
	OrgID      uuid.UUID   `json:"organizationId"`
	SiteID     uuid.UUID   `json:"siteId"`
	VMID       string      `json:"vmId"`
	VMName     string      `json:"vmName"`
	State      string      `json:"state"`
	LinkState  string      `json:"linkState"`
	Basis      string      `json:"basis,omitempty"`
	Guest      *DeviceRef  `json:"guest"`
	Candidates []Candidate `json:"candidates"`
	DecidedAt  *time.Time  `json:"decidedAt"`
	SeenAt     time.Time   `json:"seenAt"`
}

// maxFleetVMs bounds what the organization's list reads; the answer says when there are more.
const maxFleetVMs = 1000

// view builds the answers for rows. It runs in the caller's scope: rows and computers outside it are not there.
func (s *Guests) view(ctx context.Context, tx pgx.Tx, c access.Caller, rows []*guestRow) ([]GuestLink, error) {
	var ids []uuid.UUID
	for _, r := range rows {
		ids = append(ids, r.Host)
		if r.Guest != nil {
			ids = append(ids, *r.Guest)
		}
		ids = append(ids, r.Candidates...)
	}
	hosts, err := namedDevices(ctx, tx, ids)
	if err != nil {
		return nil, err
	}
	vis, err := visibleDevices(ctx, tx, c, ids)
	if err != nil {
		return nil, err
	}
	out := make([]GuestLink, 0, len(rows))
	for _, r := range rows {
		if !s.canSeeRow(c, r) {
			continue
		}
		l := GuestLink{HostID: r.Host, HostName: hosts[r.Host], OrgID: r.Org, SiteID: r.Site, VMID: r.VM.ID, VMName: r.VM.Name, State: r.VM.State,
			LinkState: LinkNone, Candidates: []Candidate{}, DecidedAt: r.DecidedAt, SeenAt: r.SeenAt}
		if g, ok := vis[derefID(r.Guest)]; ok && r.State == LinkLinked {
			l.LinkState, l.Basis, l.Guest = LinkLinked, r.Basis, &DeviceRef{ID: g.ID, Name: g.Name, Platform: g.Platform}
		}
		if l.LinkState != LinkLinked && r.State != LinkLinked {
			for _, id := range r.Candidates {
				if d, ok := vis[id]; ok {
					l.Candidates = append(l.Candidates, Candidate{DeviceRef{ID: d.ID, Name: d.Name}, r.Evidence[id.String()]})
				}
			}
			switch {
			case len(l.Candidates) > 0:
				l.LinkState = LinkProposed
			case r.State == LinkRefused:
				l.LinkState = LinkRefused
			}
		}
		out = append(out, l)
	}
	return out, nil
}

func derefID(p *uuid.UUID) uuid.UUID {
	if p == nil {
		return uuid.Nil
	}
	return *p
}

// namedDevices reads computer names; the caller's scope decides which exist.
func namedDevices(ctx context.Context, tx pgx.Tx, ids []uuid.UUID) (map[uuid.UUID]string, error) {
	out := map[uuid.UUID]string{}
	if len(ids) == 0 {
		return out, nil
	}
	rows, err := tx.Query(ctx, `SELECT id, name FROM devices WHERE id = ANY($1)`, ids)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	for rows.Next() {
		var id uuid.UUID
		var n string
		if err := rows.Scan(&id, &n); err != nil {
			return nil, err
		}
		out[id] = n
	}
	return out, rows.Err()
}

func (s *Guests) query(ctx context.Context, tx pgx.Tx, where string, args ...any) ([]*guestRow, error) {
	rows, err := tx.Query(ctx, `SELECT `+guestColumns+` FROM hyperv_guests g WHERE `+where, args...)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	var out []*guestRow
	for rows.Next() {
		r, err := scanGuest(rows)
		if err != nil {
			return nil, err
		}
		out = append(out, r)
	}
	return out, rows.Err()
}

// ForHost lists the VMs of one host with their links, for the host's virtual machine list and summary.
func (s *Guests) ForHost(ctx context.Context, c access.Caller, host uuid.UUID) ([]GuestLink, error) {
	var out []GuestLink
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := s.query(ctx, tx, `g.host_device_id = $1 ORDER BY lower(g.vm_name), g.vm_id`, host)
		if err != nil {
			return err
		}
		out, err = s.view(ctx, tx, c, rows)
		return err
	})
	if err != nil {
		return nil, err
	}
	if len(out) == 0 {
		return []GuestLink{}, nil
	}
	return out, nil
}

// GuestSide is what a computer's own page shows: the VM it is, and the VMs proposed for it.
type GuestSide struct {
	Linked   *GuestLink  `json:"linked"`
	Proposed []GuestLink `json:"proposed"`
}

// ForGuest answers for a computer: the VM it is linked to and the VMs that name it as a candidate. The viewer sees only
// those on a host they may see; the computer itself must be visible to them.
func (s *Guests) ForGuest(ctx context.Context, c access.Caller, device uuid.UUID) (*GuestSide, error) {
	side := &GuestSide{Proposed: []GuestLink{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		self, err := visibleDevices(ctx, tx, c, []uuid.UUID{device})
		if err != nil {
			return err
		}
		if _, ok := self[device]; !ok {
			return apperr.NotFound()
		}
		rows, err := s.query(ctx, tx, `(g.guest_device_id = $1 AND g.link_state = 'linked') OR (g.link_state = 'proposed' AND g.candidates @> ARRAY[$1]::uuid[])
			ORDER BY lower(g.vm_name), g.vm_id`, device)
		if err != nil {
			return err
		}
		links, err := s.view(ctx, tx, c, rows)
		if err != nil {
			return err
		}
		for _, l := range links {
			switch {
			case l.LinkState == LinkLinked && l.Guest != nil && l.Guest.ID == device:
				l := l
				side.Linked = &l
			case l.LinkState == LinkProposed:
				// Only the proposal for this computer: the others belong to the VM's own page.
				l.Candidates = slices.DeleteFunc(l.Candidates, func(x Candidate) bool { return x.ID != device })
				if len(l.Candidates) > 0 {
					side.Proposed = append(side.Proposed, l)
				}
			}
		}
		return nil
	})
	return side, err
}

// FleetPage is an organization's or a site's virtual machines.
type FleetPage struct {
	Items     []GuestLink `json:"items"`
	Truncated bool        `json:"truncated"`
}

// ForOrganization lists the virtual machines of an organization, or of one site of it, for the "Virtual machines" tab.
// Another organization's rows never appear: the query names the organization and the scope bounds it again.
func (s *Guests) ForOrganization(ctx context.Context, c access.Caller, org uuid.UUID, site *uuid.UUID) (*FleetPage, error) {
	if c.Principal == nil && !c.IsSystem() {
		return nil, apperr.Forbidden()
	}
	if !devscope.Allowed(org) || !c.CanInOrg(rbac.PermHyperVView, org) {
		return nil, apperr.NotFound()
	}
	page := &FleetPage{Items: []GuestLink{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		where, args := `g.organization_id = $1`, []any{org}
		if site != nil {
			where, args = where+` AND g.site_id = $2`, append(args, *site)
		}
		rows, err := s.query(ctx, tx, where+` ORDER BY lower(g.vm_name), g.vm_id LIMIT `+strconv.Itoa(maxFleetVMs+1), args...)
		if err != nil {
			return err
		}
		if len(rows) > maxFleetVMs {
			rows, page.Truncated = rows[:maxFleetVMs], true
		}
		page.Items, err = s.view(ctx, tx, c, rows)
		return err
	})
	return page, err
}
