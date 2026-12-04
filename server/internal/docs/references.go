package docs

import (
	"context"
	"errors"
	"slices"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrettext"
)

// Password manager references (ADR-0066, slice 1): where a secret is kept in
// the MSP's own password manager, never the secret. At an organization or a
// site; read with doc.view and changed with doc.manage; linked to assets. A
// reference is found by its name only. EasyRMM does not call any manager: a
// link is a link, opened by the person's browser.

// Managers a reference can name; "other" takes a name of its own.
var Managers = []string{"1password", "bitwarden", "dashlane", "devolutions", "keeper", "keepass", "lastpass", "passbolt", "other"}

// Limits of a reference.
const (
	MaxReferenceName   = 200
	MaxReferenceField  = 200
	MaxReferenceNotes  = 2000
	MaxReferenceAssets = 50
	MaxReferencesLevel = 2000
)

// Reference is a password manager reference.
type Reference struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         *uuid.UUID `json:"siteId"`
	Name           string     `json:"name"`
	Manager        string     `json:"manager"`
	// ManagerName names the manager when Manager is "other".
	ManagerName string     `json:"managerName"`
	Vault       string     `json:"vault"`
	ItemName    string     `json:"itemName"`
	ItemID      string     `json:"itemId"`
	URL         string     `json:"url"`
	Notes       string     `json:"notes"`
	Assets      []AssetRef `json:"assets"`
	CreatedBy   string     `json:"createdBy"`
	UpdatedBy   string     `json:"updatedBy"`
	CreatedAt   time.Time  `json:"createdAt"`
	UpdatedAt   time.Time  `json:"updatedAt"`
	CanManage   bool       `json:"canManage"`
}

// ReferenceInput is a new reference.
type ReferenceInput struct {
	Name        string      `json:"name"`
	Manager     string      `json:"manager"`
	ManagerName string      `json:"managerName"`
	Vault       string      `json:"vault"`
	ItemName    string      `json:"itemName"`
	ItemID      string      `json:"itemId"`
	URL         string      `json:"url"`
	Notes       string      `json:"notes"`
	Assets      []uuid.UUID `json:"assets"`
	// AcknowledgeSecrets says the person saw the lines of the notes that look
	// like secrets and saves anyway.
	AcknowledgeSecrets bool `json:"acknowledgeSecrets"`
}

// ReferencePatch changes what it names.
type ReferencePatch struct {
	Name               *string      `json:"name"`
	Manager            *string      `json:"manager"`
	ManagerName        *string      `json:"managerName"`
	Vault              *string      `json:"vault"`
	ItemName           *string      `json:"itemName"`
	ItemID             *string      `json:"itemId"`
	URL                *string      `json:"url"`
	Notes              *string      `json:"notes"`
	Assets             *[]uuid.UUID `json:"assets"`
	AcknowledgeSecrets bool         `json:"acknowledgeSecrets"`
}

type refFields struct {
	name, manager, managerName, vault, itemName, itemID, url, notes string
}

func (r *Reference) fields() refFields {
	return refFields{r.Name, r.Manager, r.ManagerName, r.Vault, r.ItemName, r.ItemID, r.URL, r.Notes}
}

func (f *refFields) clean() {
	f.name, f.managerName, f.vault = CleanLine(f.name), CleanLine(f.managerName), CleanLine(f.vault)
	f.itemName, f.itemID, f.url, f.notes = CleanLine(f.itemName), CleanLine(f.itemID), CleanLine(f.url), CleanText(f.notes)
	if f.manager == "" {
		f.manager = "other"
	}
	if f.manager != "other" {
		f.managerName = ""
	}
}

func (f *refFields) check() error {
	e := apperr.Fields{}
	e.Check(f.name != "", "name", "Enter a name.")
	e.Check(!tooLong(f.name, MaxReferenceName), "name", "Use at most 200 characters.")
	e.Check(slices.Contains(Managers, f.manager), "manager", "Choose one of the listed managers, or other.")
	if f.manager == "other" {
		e.Check(f.managerName != "", "managerName", "Name the password manager.")
	}
	e.Check(!tooLong(f.managerName, MaxReferenceField), "managerName", "Use at most 200 characters.")
	e.Check(!tooLong(f.vault, MaxReferenceField), "vault", "Use at most 200 characters.")
	e.Check(!tooLong(f.itemName, MaxReferenceField), "itemName", "Use at most 200 characters.")
	e.Check(!tooLong(f.itemID, MaxReferenceField), "itemId", "Use at most 200 characters.")
	e.Check(utf8.RuneCountInString(f.notes) <= MaxReferenceNotes, "notes", "Use at most 2,000 characters.")
	if f.url != "" {
		u, ok := NormalizeWebsite(f.url)
		e.Check(ok && strings.HasPrefix(u, "https://") && !strings.ContainsAny(u, "?#"), "url", "Enter an https:// address without a query or a fragment: the link that opens the item.")
		if ok {
			f.url = u
		}
	}
	return e.Err()
}

func (f refFields) changed(before refFields) []string {
	var out []string
	for _, c := range []struct {
		name string
		same bool
	}{
		{"name", f.name == before.name}, {"manager", f.manager == before.manager}, {"managerName", f.managerName == before.managerName},
		{"vault", f.vault == before.vault}, {"itemName", f.itemName == before.itemName}, {"itemId", f.itemID == before.itemID},
		{"url", f.url == before.url}, {"notes", f.notes == before.notes},
	} {
		if !c.same {
			out = append(out, c.name)
		}
	}
	return out
}

func (p ReferencePatch) apply(f refFields) refFields {
	for _, set := range []struct {
		from *string
		to   *string
	}{{p.Name, &f.name}, {p.Manager, &f.manager}, {p.ManagerName, &f.managerName}, {p.Vault, &f.vault}, {p.ItemName, &f.itemName},
		{p.ItemID, &f.itemID}, {p.URL, &f.url}, {p.Notes, &f.notes}} {
		if set.from != nil {
			*set.to = *set.from
		}
	}
	f.clean()
	return f
}

// ReferenceSubject reads "organization:ID" or "site:ID".
func ReferenceSubject(s string) (kind string, id uuid.UUID, err error) {
	k, v, ok := strings.Cut(s, ":")
	if !ok || (k != "organization" && k != "site") {
		return "", uuid.Nil, apperr.Invalid("subject", "Use organization:ID or site:ID.")
	}
	id, err = uuid.Parse(v)
	if err != nil {
		return "", uuid.Nil, apperr.Invalid("subject", "The ID is not valid.")
	}
	return k, id, nil
}

func (s *Service) referenceLevel(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (uuid.UUID, *uuid.UUID, error) {
	if kind == "organization" {
		if err := s.visibleLevel(ctx, c, id, nil); err != nil {
			return uuid.Nil, nil, err
		}
		return id, nil, nil
	}
	org, err := s.siteOf(ctx, c, id)
	if err != nil {
		return uuid.Nil, nil, err
	}
	return org, &id, nil
}

const referenceColumns = `r.id, r.organization_id, r.site_id, r.name, r.manager, r.manager_name, r.vault, r.item_name, r.item_id, r.url, r.notes,
	r.created_by, r.updated_by, r.created_at, r.updated_at`

func scanReference(row pgx.Row) (Reference, error) {
	var x Reference
	err := row.Scan(&x.ID, &x.OrganizationID, &x.SiteID, &x.Name, &x.Manager, &x.ManagerName, &x.Vault, &x.ItemName, &x.ItemID, &x.URL, &x.Notes,
		&x.CreatedBy, &x.UpdatedBy, &x.CreatedAt, &x.UpdatedAt)
	x.Assets = []AssetRef{}
	return x, err
}

func (s *Service) loadReferenceAssets(ctx context.Context, tx pgx.Tx, xs []Reference) error {
	if len(xs) == 0 {
		return nil
	}
	ids := make([]uuid.UUID, len(xs))
	idx := map[uuid.UUID]int{}
	for i, x := range xs {
		ids[i] = x.ID
		idx[x.ID] = i
	}
	rows, err := tx.Query(ctx, `SELECT l.reference_id, a.id, a.name, a.kind, a.site_id FROM credential_reference_assets l JOIN assets a ON a.id = l.asset_id
		WHERE l.reference_id = ANY ($1) ORDER BY lower(a.name), a.id`, ids)
	if err != nil {
		return err
	}
	defer rows.Close()
	for rows.Next() {
		var rid uuid.UUID
		var a AssetRef
		if err := rows.Scan(&rid, &a.ID, &a.Name, &a.Kind, &a.SiteID); err != nil {
			return err
		}
		xs[idx[rid]].Assets = append(xs[idx[rid]].Assets, a)
	}
	return rows.Err()
}

func (s *Service) shapeReference(c access.Caller, x *Reference) {
	x.CanManage = c.Can(rbac.PermDocManage, level(x.OrganizationID, x.SiteID))
}

// ListReferences lists the references of an organization (its own) or a site.
func (s *Service) ListReferences(ctx context.Context, c access.Caller, kind string, id uuid.UUID) ([]Reference, error) {
	org, site, err := s.referenceLevel(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, level(org, site)); err != nil {
		return nil, err
	}
	cond := `r.organization_id = $1 AND r.site_id IS NULL`
	if site != nil {
		cond = `r.site_id = $1`
	}
	out := []Reference{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT `+referenceColumns+` FROM credential_references r WHERE `+cond+` ORDER BY lower(r.name), r.id LIMIT $2`, id, MaxReferencesLevel)
		if err != nil {
			return err
		}
		for rows.Next() {
			x, err := scanReference(rows)
			if err != nil {
				rows.Close()
				return err
			}
			out = append(out, x)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		return s.loadReferenceAssets(ctx, tx, out)
	})
	if err != nil {
		return nil, err
	}
	for i := range out {
		s.shapeReference(c, &out[i])
	}
	return out, nil
}

// GetReference reads one reference.
func (s *Service) GetReference(ctx context.Context, c access.Caller, id uuid.UUID) (*Reference, error) {
	var x Reference
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		if x, err = scanReference(tx.QueryRow(ctx, `SELECT `+referenceColumns+` FROM credential_references r WHERE r.id = $1`, id)); err != nil {
			return err
		}
		xs := []Reference{x}
		if err := s.loadReferenceAssets(ctx, tx, xs); err != nil {
			return err
		}
		x = xs[0]
		return nil
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, level(x.OrganizationID, x.SiteID)); err != nil {
		return nil, err
	}
	s.shapeReference(c, &x)
	return &x, nil
}

// writeReferenceAssets replaces a reference's assets with those given, which
// must be the organization's and visible to the caller.
func writeReferenceAssets(ctx context.Context, tx pgx.Tx, x *Reference, assets []uuid.UUID) error {
	want := slices.Clone(assets)
	slices.SortFunc(want, func(a, b uuid.UUID) int { return strings.Compare(a.String(), b.String()) })
	want = slices.Compact(want)
	if len(want) > MaxReferenceAssets {
		return apperr.Invalid("assets", "A reference is for at most 50 assets.")
	}
	if len(want) > 0 {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM assets WHERE id = ANY ($1) AND organization_id = $2`, want, x.OrganizationID).Scan(&n); err != nil {
			return err
		}
		if n != len(want) {
			return apperr.Invalid("assets", "Link only to assets of this organization that you can see.")
		}
	}
	if _, err := tx.Exec(ctx, `DELETE FROM credential_reference_assets WHERE reference_id = $1`, x.ID); err != nil {
		return err
	}
	for _, id := range want {
		if _, err := tx.Exec(ctx, `INSERT INTO credential_reference_assets (reference_id, asset_id, organization_id) VALUES ($1, $2, $3)`, x.ID, id, x.OrganizationID); err != nil {
			return err
		}
	}
	return nil
}

// writeReferenceTerms makes a reference findable by its name, and only its
// name: never the vault, the item, the link or the notes.
func writeReferenceTerms(ctx context.Context, tx pgx.Tx, x *Reference, name string) error {
	if _, err := tx.Exec(ctx, `DELETE FROM doc_search_terms WHERE reference_id = $1`, x.ID); err != nil {
		return err
	}
	_, err := tx.Exec(ctx, `INSERT INTO doc_search_terms (organization_id, site_id, term, reference_id)
		SELECT $1, $2, t, $3 FROM (SELECT DISTINCT unnest(tsvector_to_array(to_tsvector('simple', $4))) AS t) x
		WHERE octet_length(t) <= 64 LIMIT 100`, x.OrganizationID, x.SiteID, x.ID, name)
	return err
}

func referenceEvent(c access.Caller, action string, x *Reference, d map[string]any) audit.Event {
	e := audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: x.OrganizationID,
		TargetType: "credential_reference", TargetID: x.ID.String(), Details: d}
	if x.SiteID != nil {
		e.SiteID = *x.SiteID
	}
	return e
}

// CreateReference adds a reference at an organization or a site.
func (s *Service) CreateReference(ctx context.Context, c access.Caller, kind string, id uuid.UUID, in ReferenceInput) (*Reference, error) {
	org, site, err := s.referenceLevel(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	where := level(org, site)
	if err := c.Require(rbac.PermDocView, where); err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, where); err != nil {
		return nil, err
	}
	f := refFields{in.Name, in.Manager, in.ManagerName, in.Vault, in.ItemName, in.ItemID, in.URL, in.Notes}
	f.clean()
	if err := f.check(); err != nil {
		return nil, err
	}
	secretLines := secrettext.Lines("", f.notes)
	if len(secretLines) > 0 && !in.AcknowledgeSecrets {
		return nil, secrettext.Conflict("a reference's notes", secretLines)
	}
	x := &Reference{ID: uuid.New(), OrganizationID: org, SiteID: site}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := lockLevel(ctx, tx, org, site); err != nil {
			return err
		}
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM credential_references WHERE organization_id = $1 AND site_id IS NOT DISTINCT FROM $2`, org, site).Scan(&n); err != nil {
			return err
		}
		if n >= MaxReferencesLevel {
			return apperr.Conflict("too_many_references", "This already has 2,000 references, the most one organization or site can have.")
		}
		if _, err := tx.Exec(ctx, `INSERT INTO credential_references (id, organization_id, site_id, name, manager, manager_name, vault, item_name, item_id, url, notes, created_by, updated_by)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $12)`,
			x.ID, org, site, f.name, f.manager, f.managerName, f.vault, f.itemName, f.itemID, f.url, f.notes, c.Actor.Label); err != nil {
			return err
		}
		if err := writeReferenceAssets(ctx, tx, x, in.Assets); err != nil {
			return err
		}
		if err := writeReferenceTerms(ctx, tx, x, f.name); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, referenceEvent(c, "credential_reference.create", x,
			map[string]any{"manager": f.manager, "assets": len(in.Assets), "secretLinesAcknowledged": len(secretLines)}))
	})
	if err != nil {
		return nil, err
	}
	return s.GetReference(ctx, c, x.ID)
}

// UpdateReference changes a reference. A change that changes nothing is not
// recorded.
func (s *Service) UpdateReference(ctx context.Context, c access.Caller, id uuid.UUID, p ReferencePatch) (*Reference, error) {
	cur, err := s.GetReference(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, level(cur.OrganizationID, cur.SiteID)); err != nil {
		return nil, err
	}
	before := cur.fields()
	f := p.apply(before)
	if err := f.check(); err != nil {
		return nil, err
	}
	secretLines := secrettext.Lines(before.notes, f.notes)
	if len(secretLines) > 0 && !p.AcknowledgeSecrets {
		return nil, secrettext.Conflict("a reference's notes", secretLines)
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := lockLevel(ctx, tx, cur.OrganizationID, cur.SiteID); err != nil {
			return err
		}
		var locked bool
		if err := tx.QueryRow(ctx, `SELECT true FROM credential_references WHERE id = $1 FOR UPDATE`, id).Scan(&locked); err != nil {
			return err
		}
		fields := f.changed(before)
		if len(fields) > 0 {
			if _, err := tx.Exec(ctx, `UPDATE credential_references SET name = $2, manager = $3, manager_name = $4, vault = $5, item_name = $6, item_id = $7, url = $8, notes = $9, updated_by = $10 WHERE id = $1`,
				id, f.name, f.manager, f.managerName, f.vault, f.itemName, f.itemID, f.url, f.notes, c.Actor.Label); err != nil {
				return err
			}
			if slices.Contains(fields, "name") {
				if err := writeReferenceTerms(ctx, tx, cur, f.name); err != nil {
					return err
				}
			}
		}
		assetsChanged := false
		if p.Assets != nil {
			have := make([]uuid.UUID, len(cur.Assets))
			for i, a := range cur.Assets {
				have[i] = a.ID
			}
			want := slices.Clone(*p.Assets)
			assetsChanged = !sameIDs(have, want)
			if assetsChanged {
				if err := writeReferenceAssets(ctx, tx, cur, *p.Assets); err != nil {
					return err
				}
			}
		}
		if len(fields) == 0 && !assetsChanged {
			return nil
		}
		d := map[string]any{"fields": nonNil(fields), "assetsChanged": assetsChanged}
		if len(secretLines) > 0 && slices.Contains(fields, "notes") {
			d["secretLinesAcknowledged"] = len(secretLines)
		}
		return s.audit.Write(ctx, tx, referenceEvent(c, "credential_reference.update", cur, d))
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	return s.GetReference(ctx, c, id)
}

func sameIDs(a, b []uuid.UUID) bool {
	less := func(x, y uuid.UUID) int { return strings.Compare(x.String(), y.String()) }
	a, b = slices.Clone(a), slices.Clone(b)
	slices.SortFunc(a, less)
	slices.SortFunc(b, less)
	return slices.Equal(slices.Compact(a), slices.Compact(b))
}

// DeleteReference removes a reference.
func (s *Service) DeleteReference(ctx context.Context, c access.Caller, id uuid.UUID) error {
	cur, err := s.GetReference(ctx, c, id)
	if err != nil {
		return err
	}
	if err := c.Require(rbac.PermDocManage, level(cur.OrganizationID, cur.SiteID)); err != nil {
		return err
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM credential_references WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, referenceEvent(c, "credential_reference.delete", cur, map[string]any{"manager": cur.Manager}))
	})
}
