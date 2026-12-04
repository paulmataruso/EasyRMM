package docs

import (
	"context"
	"errors"
	"math"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Custom fields (ADR-0066, slice 6): definitions that are shared by every
// organization (settings.manage) or an organization's own (org.manage), and
// the values they hold on an organization, a site, a contact or an asset
// (doc.manage there). There is no secret type: secrets are slice 7's.

// Field types.
const (
	FieldText    = "text"
	FieldNumber  = "number"
	FieldDate    = "date"
	FieldBoolean = "boolean"
	FieldChoice  = "choice"
	FieldURL     = "url"
)

// Subjects a custom field can be on.
var fieldSubjects = []string{"organization", "site", "contact", "asset"}

var fieldTypes = []string{FieldText, FieldNumber, FieldDate, FieldBoolean, FieldChoice, FieldURL}

var fieldKey = regexp.MustCompile(`^[a-z][a-z0-9_]{0,49}$`)

// Limits on custom fields.
const (
	MaxFieldsPerOrganization = 100
	MaxTextValue             = 500
	MaxChoices               = 50
)

// FieldDef is a custom field's definition.
type FieldDef struct {
	ID uuid.UUID `json:"id"`
	// OrganizationID is empty for a shared definition.
	OrganizationID *uuid.UUID `json:"organizationId"`
	Shared         bool       `json:"shared"`
	Subject        string     `json:"subject"`
	AssetKinds     []string   `json:"assetKinds"`
	Label          string     `json:"label"`
	Key            string     `json:"key"`
	Type           string     `json:"type"`
	Choices        []string   `json:"choices"`
	Required       bool       `json:"required"`
	Position       int        `json:"position"`
	CanManage      bool       `json:"canManage"`
}

// FieldDefInput makes or replaces a definition. A definition's subject,
// key and type are fixed once made, since values depend on them.
type FieldDefInput struct {
	Subject    string   `json:"subject"`
	AssetKinds []string `json:"assetKinds"`
	Label      string   `json:"label"`
	Key        string   `json:"key"`
	Type       string   `json:"type"`
	Choices    []string `json:"choices"`
	Required   bool     `json:"required"`
	Position   int      `json:"position"`
}

func (in *FieldDefInput) check(creating bool) error {
	in.Label = CleanLine(in.Label)
	in.Key = strings.TrimSpace(in.Key)
	f := apperr.Fields{}
	f.Check(in.Label != "" && !tooLong(in.Label, 100), "label", "Give the field a label of up to 100 characters.")
	f.Check(in.Position >= 0 && in.Position <= 10000, "position", "Use a number from 0 to 10,000.")
	if creating {
		f.Check(slices.Contains(fieldSubjects, in.Subject), "subject", "Choose organizations, sites, contacts or assets.")
		f.Check(fieldKey.MatchString(in.Key), "key", "Use lower-case letters, digits and underscores, starting with a letter, up to 50.")
		f.Check(slices.Contains(fieldTypes, in.Type), "type", "Choose text, number, date, yes or no, a choice or a URL.")
	}
	if in.Type == FieldChoice {
		var clean []string
		for _, c := range in.Choices {
			if c = CleanLine(c); c != "" && !slices.Contains(clean, c) {
				clean = append(clean, c)
			}
		}
		in.Choices = clean
		f.Check(len(clean) >= 1 && len(clean) <= MaxChoices, "choices", "List from 1 to 50 choices.")
		for _, c := range clean {
			f.Check(!tooLong(c, 100), "choices", "A choice can be up to 100 characters.")
		}
	} else {
		in.Choices = []string{}
	}
	if in.Subject == "asset" {
		for _, k := range in.AssetKinds {
			f.Check(assetKinds[k], "assetKinds", "Unknown asset kind.")
		}
	} else {
		in.AssetKinds = []string{}
	}
	if in.AssetKinds == nil {
		in.AssetKinds = []string{}
	}
	return f.Err()
}

// assetKinds are the asset kinds the database accepts.
var assetKinds = map[string]bool{
	"workstation": true, "laptop": true, "server": true, "virtual_machine": true, "virtualization_host": true, "firewall": true,
	"router": true, "switch": true, "wireless_access_point": true, "network_device": true, "printer": true, "ups": true,
	"storage": true, "mobile_device": true, "internet_connection": true, "licence": true, "other": true,
}

const fieldColumns = `d.id, d.organization_id, d.subject, d.asset_kinds, d.label, d.key, d.field_type, d.choices, d.required, d.position`

func scanFieldDef(row pgx.Row) (FieldDef, error) {
	var d FieldDef
	err := row.Scan(&d.ID, &d.OrganizationID, &d.Subject, &d.AssetKinds, &d.Label, &d.Key, &d.Type, &d.Choices, &d.Required, &d.Position)
	d.Shared = d.OrganizationID == nil
	return d, err
}

func (d *FieldDef) can(c access.Caller) bool {
	if d.Shared {
		return c.CanGlobal(rbac.PermSettingsManage)
	}
	return c.Can(rbac.PermOrgManage, rbac.Org(*d.OrganizationID))
}

// ListSharedFields lists the shared definitions, to anyone who may read
// documentation anywhere.
func (s *Service) ListSharedFields(ctx context.Context, c access.Caller) ([]FieldDef, error) {
	if !c.CanAnywhere(rbac.PermDocView) {
		return nil, apperr.Forbidden()
	}
	return s.listFields(ctx, c, `d.organization_id IS NULL`, nil, c)
}

// ListFields lists the definitions in force in an organization: the shared
// ones and its own, in the order the console shows them.
func (s *Service) ListFields(ctx context.Context, c access.Caller, org uuid.UUID) ([]FieldDef, error) {
	if err := s.visibleLevel(ctx, c, org, nil); err != nil {
		return nil, err
	}
	if !c.CanInOrg(rbac.PermDocView, org) && !c.Can(rbac.PermDocView, rbac.Org(org)) {
		return nil, apperr.Forbidden()
	}
	return s.listFields(ctx, c, `(d.organization_id IS NULL OR d.organization_id = $1)`, &org, c)
}

func (s *Service) listFields(ctx context.Context, c access.Caller, where string, org *uuid.UUID, caller access.Caller) ([]FieldDef, error) {
	out := []FieldDef{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var args []any
		if org != nil {
			args = append(args, *org)
		}
		rows, err := tx.Query(ctx, `SELECT `+fieldColumns+` FROM custom_field_definitions d WHERE `+where+`
			ORDER BY d.subject, d.position, d.label, d.id`, args...)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			d, err := scanFieldDef(rows)
			if err != nil {
				return err
			}
			d.CanManage = d.can(caller)
			out = append(out, d)
		}
		return rows.Err()
	})
	return out, err
}

func fieldEvent(c access.Caller, action string, d *FieldDef, id uuid.UUID, details map[string]any) audit.Event {
	e := audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, TargetType: "custom_field", TargetID: id.String(), Details: details}
	if d.OrganizationID != nil {
		e.OrganizationID = *d.OrganizationID
	}
	return e
}

// CreateField adds a definition: shared when org is nil (settings.manage),
// else the organization's own (org.manage).
func (s *Service) CreateField(ctx context.Context, c access.Caller, org *uuid.UUID, in FieldDefInput) (*FieldDef, error) {
	if org == nil {
		if err := c.RequireGlobal(rbac.PermSettingsManage); err != nil {
			return nil, err
		}
	} else {
		if err := s.visibleLevel(ctx, c, *org, nil); err != nil {
			return nil, err
		}
		if err := c.Require(rbac.PermOrgManage, rbac.Org(*org)); err != nil {
			return nil, err
		}
	}
	if err := in.check(true); err != nil {
		return nil, err
	}
	var id uuid.UUID
	d := &FieldDef{OrganizationID: org, Subject: in.Subject}
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		// A key is one thing in an organization: a shared definition's key
		// cannot be used again there, whichever came first.
		var taken bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS (SELECT 1 FROM custom_field_definitions WHERE subject = $1 AND key = $2
			AND (organization_id IS NULL OR $3::uuid IS NULL OR organization_id = $3))`, in.Subject, in.Key, org).Scan(&taken); err != nil {
			return err
		}
		if taken {
			return apperr.Conflict("key_in_use", "A field with this key already exists for this kind of record.")
		}
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM custom_field_definitions WHERE organization_id IS NOT DISTINCT FROM $1`, org).Scan(&n); err != nil {
			return err
		}
		if n >= MaxFieldsPerOrganization {
			return apperr.Conflict("too_many_fields", "That is the most custom fields there can be: 100.")
		}
		if err := tx.QueryRow(ctx, `INSERT INTO custom_field_definitions (organization_id, subject, asset_kinds, label, key, field_type, choices, required, position)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) RETURNING id`,
			org, in.Subject, in.AssetKinds, in.Label, in.Key, in.Type, in.Choices, in.Required, in.Position).Scan(&id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, fieldEvent(c, "custom_field.create", d, id, map[string]any{"type": in.Type, "subject": in.Subject, "shared": org == nil}))
	})
	if database.IsUniqueViolation(err) {
		return nil, apperr.Conflict("key_in_use", "A field with this key already exists for this kind of record.")
	}
	if err != nil {
		return nil, err
	}
	return s.getField(ctx, c, id)
}

func (s *Service) getField(ctx context.Context, c access.Caller, id uuid.UUID) (*FieldDef, error) {
	var d FieldDef
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		d, err = scanFieldDef(tx.QueryRow(ctx, `SELECT `+fieldColumns+` FROM custom_field_definitions d WHERE d.id = $1`, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if d.Shared {
		if !c.CanAnywhere(rbac.PermDocView) {
			return nil, apperr.NotFound()
		}
	} else if err := c.Require(rbac.PermDocView, rbac.Org(*d.OrganizationID)); err != nil {
		return nil, err
	}
	d.CanManage = d.can(c)
	return &d, nil
}

func (s *Service) manageField(ctx context.Context, c access.Caller, id uuid.UUID) (*FieldDef, error) {
	d, err := s.getField(ctx, c, id)
	if err != nil {
		return nil, err
	}
	if !d.CanManage {
		return nil, apperr.Forbidden()
	}
	return d, nil
}

// UpdateField changes a definition's label, choices, kinds, requirement
// and position; its subject, key and type stay. Choices can be removed:
// values that used one keep it until they are changed.
func (s *Service) UpdateField(ctx context.Context, c access.Caller, id uuid.UUID, in FieldDefInput) (*FieldDef, error) {
	cur, err := s.manageField(ctx, c, id)
	if err != nil {
		return nil, err
	}
	in.Subject, in.Key, in.Type = cur.Subject, cur.Key, cur.Type
	if err := in.check(false); err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE custom_field_definitions SET label = $2, asset_kinds = $3, choices = $4, required = $5, position = $6 WHERE id = $1`,
			id, in.Label, in.AssetKinds, in.Choices, in.Required, in.Position); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, fieldEvent(c, "custom_field.update", cur, id, map[string]any{"type": cur.Type, "subject": cur.Subject, "shared": cur.Shared}))
	})
	if err != nil {
		return nil, err
	}
	return s.getField(ctx, c, id)
}

// DeleteField removes a definition and every value it holds.
func (s *Service) DeleteField(ctx context.Context, c access.Caller, id uuid.UUID) error {
	cur, err := s.manageField(ctx, c, id)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var values int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM custom_field_values WHERE field_id = $1`, id).Scan(&values); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM custom_field_definitions WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, fieldEvent(c, "custom_field.delete", cur, id,
			map[string]any{"type": cur.Type, "subject": cur.Subject, "shared": cur.Shared, "values": values}))
	})
}

// ---------------------------------------------------------------------------
// Values
// ---------------------------------------------------------------------------

// NormalizeFieldValue checks a value against a definition's type and
// returns it as stored: numbers in their shortest form, dates as
// YYYY-MM-DD, yes or no as true or false, URLs as http or https. An empty
// value is no value.
func NormalizeFieldValue(d FieldDef, v string) (string, error) {
	v = CleanLine(v)
	if v == "" {
		return "", nil
	}
	bad := func(msg string) error { return apperr.Invalid(d.Key, msg) }
	switch d.Type {
	case FieldText:
		if tooLong(v, MaxTextValue) {
			return "", bad("Use at most 500 characters.")
		}
	case FieldNumber:
		f, err := strconv.ParseFloat(v, 64)
		if err != nil || math.IsInf(f, 0) || math.IsNaN(f) || strings.ContainsAny(v, "xXpP_") {
			return "", bad("Enter a number.")
		}
		return strconv.FormatFloat(f, 'f', -1, 64), nil
	case FieldDate:
		t, err := time.Parse(time.DateOnly, v)
		if err != nil {
			return "", bad("Enter a date as YYYY-MM-DD.")
		}
		return t.Format(time.DateOnly), nil
	case FieldBoolean:
		switch strings.ToLower(v) {
		case "true", "yes", "y", "1":
			return "true", nil
		case "false", "no", "n", "0":
			return "false", nil
		}
		return "", bad("Choose yes or no.")
	case FieldChoice:
		if !slices.Contains(d.Choices, v) {
			return "", bad("Choose one of: " + strings.Join(d.Choices, ", ") + ".")
		}
	case FieldURL:
		u, ok := NormalizeWebsite(v)
		if !ok {
			return "", bad("Enter an http or https address.")
		}
		return u, nil
	}
	return v, nil
}

// FieldValue is a definition with the value a record holds for it, if any.
type FieldValue struct {
	FieldDef
	Value *string `json:"value"`
}

// valueSubject is the record custom field values are read or written for.
type valueSubject struct {
	kind                 string
	id                   uuid.UUID
	org                  uuid.UUID
	site, contact, asset *uuid.UUID
	siteForPermission    *uuid.UUID
	assetKind            string
}

func (s *Service) valueSubject(ctx context.Context, c access.Caller, kind string, id uuid.UUID) (*valueSubject, error) {
	v := &valueSubject{kind: kind, id: id}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		switch kind {
		case "organization":
			v.org = id
			return tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1`, id).Scan(&v.org)
		case "site":
			v.site, v.siteForPermission = &id, &id
			return tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, id).Scan(&v.org)
		case "contact":
			v.contact = &id
			return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM contacts WHERE id = $1`, id).Scan(&v.org, &v.siteForPermission)
		case "asset":
			var site uuid.UUID
			v.asset = &id
			if err := tx.QueryRow(ctx, `SELECT organization_id, site_id, kind FROM assets WHERE id = $1`, id).Scan(&v.org, &site, &v.assetKind); err != nil {
				return err
			}
			v.siteForPermission = &site
			return nil
		}
		return pgx.ErrNoRows
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	return v, c.Require(rbac.PermDocView, level(v.org, v.siteForPermission))
}

func (v *valueSubject) applies(d FieldDef) bool {
	return d.Subject == v.kind && (v.kind != "asset" || len(d.AssetKinds) == 0 || slices.Contains(d.AssetKinds, v.assetKind))
}

// where selects the value rows of the subject, which is the argument
// numbered n, and the argument itself.
func (v *valueSubject) where(n int) (string, any) {
	p := "$" + strconv.Itoa(n)
	switch {
	case v.site != nil:
		return `site_id = ` + p, *v.site
	case v.contact != nil:
		return `contact_id = ` + p, *v.contact
	case v.asset != nil:
		return `asset_id = ` + p, *v.asset
	}
	return `site_id IS NULL AND contact_id IS NULL AND asset_id IS NULL AND organization_id = ` + p, v.org
}

// GetFieldValues lists the custom fields that apply to a record, with the
// values it holds.
func (s *Service) GetFieldValues(ctx context.Context, c access.Caller, kind string, id uuid.UUID) ([]FieldValue, error) {
	sub, err := s.valueSubject(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	defs, err := s.listFields(ctx, c, `(d.organization_id IS NULL OR d.organization_id = $1)`, &sub.org, c)
	if err != nil {
		return nil, err
	}
	canManage := c.Can(rbac.PermDocManage, level(sub.org, sub.siteForPermission))
	out := []FieldValue{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		cond, arg := sub.where(1)
		rows, err := tx.Query(ctx, `SELECT field_id, value FROM custom_field_values WHERE `+cond, arg)
		if err != nil {
			return err
		}
		defer rows.Close()
		held := map[uuid.UUID]string{}
		for rows.Next() {
			var f uuid.UUID
			var val string
			if err := rows.Scan(&f, &val); err != nil {
				return err
			}
			held[f] = val
		}
		if err := rows.Err(); err != nil {
			return err
		}
		for _, d := range defs {
			if !sub.applies(d) {
				continue
			}
			d.CanManage = canManage
			fv := FieldValue{FieldDef: d}
			if v, ok := held[d.ID]; ok {
				fv.Value = &v
			}
			out = append(out, fv)
		}
		return nil
	})
	return out, err
}

// FieldChanges is a set of custom field values checked against the record's
// definitions, ready to be written. Values are set through each subject's own
// PATCH (an organization's or a site's details, a contact, an asset): the
// request is checked first, so that a refused value changes nothing, then the
// subject is changed, then the values are written.
type FieldChanges struct {
	svc     *Service
	sub     *valueSubject
	changes []fieldChange
}

type fieldChange struct {
	def   FieldDef
	value string
}

// PrepareFieldValues checks values, by the fields' keys, for a record: that
// the caller may manage its documentation, that each field applies to it,
// that each value suits its type, and that no required field is cleared. A
// null or empty value clears. It returns nil when there are no values.
func (s *Service) PrepareFieldValues(ctx context.Context, c access.Caller, kind string, id uuid.UUID, values map[string]*string) (*FieldChanges, error) {
	if len(values) == 0 {
		return nil, nil
	}
	sub, err := s.valueSubject(ctx, c, kind, id)
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, level(sub.org, sub.siteForPermission)); err != nil {
		return nil, err
	}
	defs, err := s.listFields(ctx, c, `(d.organization_id IS NULL OR d.organization_id = $1)`, &sub.org, c)
	if err != nil {
		return nil, err
	}
	byKey := map[string]FieldDef{}
	for _, d := range defs {
		if sub.applies(d) {
			byKey[d.Key] = d
		}
	}
	var changes []fieldChange
	f := apperr.Fields{}
	for key, p := range values {
		d, ok := byKey[key]
		if !ok {
			f.Add(key, "There is no such field for this record.")
			continue
		}
		raw := ""
		if p != nil {
			raw = *p
		}
		v, err := NormalizeFieldValue(d, raw)
		if err != nil {
			var ae *apperr.Error
			if errors.As(err, &ae) {
				f.Add(key, ae.Fields[key])
			}
			continue
		}
		if v == "" && d.Required {
			f.Add(key, "This field is required.")
			continue
		}
		changes = append(changes, fieldChange{d, v})
	}
	if err := f.Err(); err != nil {
		return nil, err
	}
	slices.SortFunc(changes, func(a, b fieldChange) int { return strings.Compare(a.def.Key, b.def.Key) })
	return &FieldChanges{svc: s, sub: sub, changes: changes}, nil
}

// Apply writes the values in one transaction, with the terms that make them
// searchable and one audit record naming the fields, never the values.
func (fc *FieldChanges) Apply(ctx context.Context, c access.Caller) error {
	if fc == nil || len(fc.changes) == 0 {
		return nil
	}
	sub := fc.sub
	return fc.svc.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		ids := make([]string, 0, len(fc.changes))
		for _, ch := range fc.changes {
			cond, arg := sub.where(2)
			if ch.value == "" {
				// The value's terms go with it, by the foreign key's cascade.
				if _, err := tx.Exec(ctx, `DELETE FROM custom_field_values WHERE field_id = $1 AND `+cond, ch.def.ID, arg); err != nil {
					return err
				}
				ids = append(ids, ch.def.ID.String())
				continue
			}
			var vid uuid.UUID
			err := tx.QueryRow(ctx, `UPDATE custom_field_values SET value = $3 WHERE field_id = $1 AND `+cond+` RETURNING id`, ch.def.ID, arg, ch.value).Scan(&vid)
			if errors.Is(err, pgx.ErrNoRows) {
				err = tx.QueryRow(ctx, `INSERT INTO custom_field_values (field_id, organization_id, site_id, contact_id, asset_id, value) VALUES ($1, $2, $3, $4, $5, $6) RETURNING id`,
					ch.def.ID, sub.org, sub.site, sub.contact, sub.asset, ch.value).Scan(&vid)
			}
			if err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `DELETE FROM doc_search_terms WHERE custom_field_value_id = $1`, vid); err != nil {
				return err
			}
			if _, err := tx.Exec(ctx, `INSERT INTO doc_search_terms (organization_id, site_id, term, custom_field_value_id)
				SELECT $1, $2, t, $3 FROM (SELECT DISTINCT unnest(tsvector_to_array(to_tsvector('simple', $4))) AS t) x
				WHERE octet_length(t) <= 64 LIMIT $5`, sub.org, sub.siteForPermission, vid, ch.value, MaxTermsPerPage); err != nil {
				return err
			}
			ids = append(ids, ch.def.ID.String())
		}
		e := audit.Event{Actor: c.Actor, Action: "custom_field.values_update", Outcome: audit.Success, OrganizationID: sub.org,
			TargetType: sub.kind, TargetID: sub.id.String(), Details: map[string]any{"fieldIds": ids}}
		if sub.siteForPermission != nil {
			e.SiteID = *sub.siteForPermission
		}
		return fc.svc.audit.Write(ctx, tx, e)
	})
}
