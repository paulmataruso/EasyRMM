package docs

import (
	"bytes"
	"context"
	"errors"
	"slices"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Pages linked to assets (ADR-0066, slice 2): a page says which assets it is
// about, and an asset lists its pages. A device's own pages are the pages of
// the device (device_id); these links are for the assets, which outlive their
// devices.

// MaxPageAssetLinks is the most assets one page links to.
const MaxPageAssetLinks = 50

// AssetRef is an asset a page links to.
type AssetRef struct {
	ID     uuid.UUID `json:"id"`
	Name   string    `json:"name"`
	Kind   string    `json:"kind"`
	SiteID uuid.UUID `json:"siteId"`
}

// PageAssets lists the assets a page links to, as far as the caller sees
// them. It needs what reading the page needs.
func (s *Service) PageAssets(ctx context.Context, c access.Caller, pageID uuid.UUID) ([]AssetRef, error) {
	if _, err := s.GetPage(ctx, c, pageID); err != nil {
		return nil, err
	}
	out := []AssetRef{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		out, err = pageAssets(ctx, tx, pageID)
		return err
	})
	return out, err
}

func pageAssets(ctx context.Context, tx pgx.Tx, pageID uuid.UUID) ([]AssetRef, error) {
	rows, err := tx.Query(ctx, `SELECT a.id, a.name, a.kind, a.site_id FROM doc_page_links l JOIN assets a ON a.id = l.asset_id
		WHERE l.page_id = $1 ORDER BY lower(a.name), a.id`, pageID)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := []AssetRef{}
	for rows.Next() {
		var x AssetRef
		if err := rows.Scan(&x.ID, &x.Name, &x.Kind, &x.SiteID); err != nil {
			return nil, err
		}
		out = append(out, x)
	}
	return out, rows.Err()
}

// SetPageAssets makes the page's links exactly the assets given: those added
// and removed are recorded by their IDs (never a name or a text). The assets
// must be the organization's and visible to the caller, who needs doc.manage at
// the page's level. A page in the trash is not linked. A change of links is
// not a revision of the page, so it never makes one stale.
func (s *Service) SetPageAssets(ctx context.Context, c access.Caller, pageID uuid.UUID, assets []uuid.UUID) ([]AssetRef, error) {
	p, err := s.GetPage(ctx, c, pageID)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, level(p.OrganizationID, p.SiteID)); err != nil {
		return nil, err
	}
	if p.DeletedAt != nil {
		return nil, apperr.Conflict("page_deleted", "This page is in the trash. Restore it to change what it links to.")
	}
	want := slices.Clone(assets)
	slices.SortFunc(want, func(a, b uuid.UUID) int { return bytes.Compare(a[:], b[:]) })
	want = slices.Compact(want)
	if len(want) > MaxPageAssetLinks {
		return nil, apperr.Invalid("assets", "A page links to at most 50 assets.")
	}
	if err := s.allowSave(c); err != nil {
		return nil, err
	}
	var out []AssetRef
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `SELECT 1 FROM doc_pages WHERE id = $1 FOR UPDATE`, pageID); err != nil {
			return err
		}
		if len(want) > 0 {
			var n int
			if err := tx.QueryRow(ctx, `SELECT count(*) FROM assets WHERE id = ANY ($1) AND organization_id = $2`, want, p.OrganizationID).Scan(&n); err != nil {
				return err
			}
			if n != len(want) {
				return apperr.Invalid("assets", "Link only to assets of this organization that you can see.")
			}
		}
		rows, err := tx.Query(ctx, `SELECT asset_id FROM doc_page_links WHERE page_id = $1`, pageID)
		if err != nil {
			return err
		}
		var have []uuid.UUID
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				rows.Close()
				return err
			}
			have = append(have, id)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		var added, removed []string
		for _, id := range want {
			if !slices.Contains(have, id) {
				added = append(added, id.String())
				if _, err := tx.Exec(ctx, `INSERT INTO doc_page_links (page_id, asset_id, organization_id, created_by) VALUES ($1, $2, $3, $4)`,
					pageID, id, p.OrganizationID, c.Actor.Label); err != nil {
					return err
				}
			}
		}
		for _, id := range have {
			if !slices.Contains(want, id) {
				removed = append(removed, id.String())
				if _, err := tx.Exec(ctx, `DELETE FROM doc_page_links WHERE page_id = $1 AND asset_id = $2`, pageID, id); err != nil {
					return err
				}
			}
		}
		if len(added)+len(removed) > 0 {
			if err := s.audit.Write(ctx, tx, pageEvent(c, "doc_page.links_update", p, map[string]any{"added": nonNil(added), "removed": nonNil(removed)})); err != nil {
				return err
			}
		}
		out, err = pageAssets(ctx, tx, pageID)
		return err
	})
	if err != nil {
		return nil, err
	}
	return out, nil
}

func nonNil(s []string) []string {
	if s == nil {
		return []string{}
	}
	return s
}

// AssetPages lists the pages that link to an asset (not their text): those in
// the trash and the restricted ones the caller may not read are left out.
func (s *Service) AssetPages(ctx context.Context, c access.Caller, assetID uuid.UUID) ([]Page, error) {
	var org uuid.UUID
	var site uuid.UUID
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM assets WHERE id = $1`, assetID).Scan(&org, &site)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, rbac.Site(org, site)); err != nil {
		return nil, err
	}
	out := []Page{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+pageColumns+` FROM doc_page_links l JOIN doc_pages p ON p.id = l.page_id
			WHERE l.asset_id = $1 AND p.deleted_at IS NULL ORDER BY lower(p.title), p.id LIMIT 500`, assetID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			p, err := scanPage(rows, false)
			if err != nil {
				return err
			}
			if p.Restricted && !c.Can(rbac.PermDocViewRestricted, level(p.OrganizationID, p.SiteID)) {
				continue
			}
			s.pageCaps(c, &p)
			out = append(out, p)
		}
		return rows.Err()
	})
	return out, err
}
