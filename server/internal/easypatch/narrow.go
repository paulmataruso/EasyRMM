package easypatch

// Narrowing Patching's job and alert lists, and their counts, to a site or a
// device group. EasyPatch lists both by organization only, so EasyRMM reads
// the organization's pages and keeps those of the place's devices.

import (
	"context"
	"errors"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Place narrows a list to a site, or to a device group of one; zero narrows
// nothing.
type Place struct {
	SiteID, GroupID uuid.UUID
}

// narrowed is a place the caller may see patching of: its organization and
// the linked devices there, by endpoint.
type narrowed struct {
	organizationID uuid.UUID
	devices        map[uuid.UUID]deviceRow
}

func (n *narrowed) has(endpoint uuid.UUID) bool {
	_, ok := n.devices[endpoint]
	return ok
}

// narrow resolves a place, or returns nil when there is none to narrow to. A
// site or group the caller may not see patching of is not found, and it must
// agree with the organization (and site) asked for with it.
func (s *Service) narrow(ctx context.Context, c access.Caller, organizationID uuid.UUID, p Place) (*narrowed, error) {
	if p.SiteID == uuid.Nil && p.GroupID == uuid.Nil {
		return nil, nil
	}
	var org, site uuid.UUID
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if p.GroupID != uuid.Nil {
			return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM device_groups WHERE id = $1`, p.GroupID).Scan(&org, &site)
		}
		site = p.SiteID
		return tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, site).Scan(&org)
	})
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		return nil, apperr.NotFound()
	case err != nil:
		return nil, err
	case !c.Can(rbac.PermPatchView, rbac.Site(org, site)):
		return nil, apperr.NotFound()
	case p.SiteID != uuid.Nil && p.SiteID != site:
		return nil, apperr.Invalid("groupId", "Choose a group of the site.")
	case organizationID != uuid.Nil && organizationID != org:
		if p.SiteID == uuid.Nil {
			return nil, apperr.Invalid("groupId", "Choose a group of the organization.")
		}
		return nil, apperr.Invalid("siteId", "Choose a site of the organization.")
	}
	out := &narrowed{organizationID: org, devices: map[uuid.UUID]deviceRow{}}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, deviceSelect+` WHERE e.state = 'linked' AND e.endpoint_id IS NOT NULL
			AND d.site_id = $1 AND ($2::uuid IS NULL OR d.device_group_id = $2)`, site, nullID(p.GroupID))
		if err != nil {
			return err
		}
		for rows.Next() {
			d, err := scanDevice(rows)
			if err != nil {
				return err
			}
			if c.Can(rbac.PermDeviceView, d.resource()) && c.Can(rbac.PermPatchView, d.resource()) {
				out.devices[*d.endpointID] = d
			}
		}
		return rows.Err()
	})
	return out, err
}

// maxNarrowPages is how many pages of an organization's list are searched for
// a place's entries.
const maxNarrowPages = 25

// narrowPages reads a list page by page and keeps what matches, until the
// list ends, enough match (enough of 0 reads them all) or maxNarrowPages.
// capped says pages were left unread.
func narrowPages[T any](read func(page int) (Page[T], error), keep func(T) bool, enough int) (out []T, capped bool, err error) {
	for page := 1; ; page++ {
		p, err := read(page)
		if err != nil {
			return nil, false, err
		}
		for _, item := range p.Items {
			if keep(item) {
				out = append(out, item)
			}
		}
		switch {
		case len(p.Items) == 0 || page*PageSize >= p.TotalCount:
			return out, false, nil
		case page == maxNarrowPages || (enough > 0 && len(out) >= enough):
			return out, true, nil
		}
	}
}
