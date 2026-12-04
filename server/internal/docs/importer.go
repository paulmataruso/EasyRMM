package docs

import (
	"bytes"
	"context"
	"encoding/csv"
	"errors"
	"fmt"
	"io"
	"slices"
	"strings"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/assets"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrettext"
)

// Import from CSV (ADR-0066, slice 6): contacts and assets, by doc.manage at
// the organization. At most 5,000 rows and 5 MiB. Every import is run twice
// by the console: first as a dry run, which does everything in a transaction
// that is rolled back and lists each row's problem and what would be
// created or changed; then for real, in one transaction, with one audit
// record that carries the counts. A real import with any row in error
// changes nothing. A row with an id from an export of the same organization
// updates that contact or asset; other rows create. An empty cell leaves
// what is there. Import never writes an agent value and never touches
// another organization.

// Limits of an import.
const (
	MaxImportRows  = 5000
	MaxImportBytes = 5 << 20
)

// ImportError is a row's problem. Row counts the data rows from 1; the
// header is row 0.
type ImportError struct {
	Row     int    `json:"row"`
	Column  string `json:"column,omitempty"`
	Message string `json:"message"`
}

// ImportResult says what an import did, or with DryRun what it would do.
type ImportResult struct {
	DryRun bool `json:"dryRun"`
	// Applied is true when the changes were made: a real run without a
	// row in error.
	Applied   bool          `json:"applied"`
	Rows      int           `json:"rows"`
	Created   int           `json:"created"`
	Updated   int           `json:"updated"`
	Unchanged int           `json:"unchanged"`
	Errors    []ImportError `json:"errors"`
}

// Errors are listed up to this many; Rows still says how many were read.
const maxImportErrors = 200

var errRolledBack = errors.New("docs: import rolled back")

// csvTable is a parsed file: the header's columns, lower case, and the data
// rows.
type csvTable struct {
	cols []string
	rows [][]string
}

// cell is a row's value in a column, empty when the column is absent, with
// the spreadsheet guard of an export taken off.
func (t *csvTable) cell(row []string, col string) string {
	i := slices.Index(t.cols, col)
	if i < 0 || i >= len(row) {
		return ""
	}
	return csvUnguard(CleanLine(row[i]))
}

// csvGuard stops a spreadsheet from running typed text as a formula: a
// value that starts with =, +, - or @ is written with a leading apostrophe.
func csvGuard(s string) string {
	if s != "" && strings.ContainsRune("=+-@\t\r", rune(s[0])) {
		return "'" + s
	}
	return s
}

func csvUnguard(s string) string {
	if len(s) > 1 && s[0] == '\'' && strings.ContainsRune("=+-@", rune(s[1])) {
		return s[1:]
	}
	return s
}

func parseCSV(data []byte, allowed []string, required ...string) (*csvTable, error) {
	if len(data) > MaxImportBytes {
		return nil, apperr.Invalid("file", "The file is larger than 5 MiB.")
	}
	data = bytes.TrimPrefix(data, []byte("\xef\xbb\xbf"))
	if !utf8.Valid(data) {
		return nil, apperr.Invalid("file", "The file is not UTF-8 text. Save it as CSV (UTF-8).")
	}
	r := csv.NewReader(bytes.NewReader(data))
	r.FieldsPerRecord = -1
	r.TrimLeadingSpace = true
	var t csvTable
	for {
		rec, err := r.Read()
		if errors.Is(err, io.EOF) {
			break
		}
		if err != nil {
			return nil, apperr.Invalid("file", "The file is not valid CSV: "+err.Error())
		}
		if t.cols == nil {
			for _, h := range rec {
				t.cols = append(t.cols, strings.ToLower(strings.TrimSpace(h)))
			}
			continue
		}
		if len(rec) == 1 && strings.TrimSpace(rec[0]) == "" {
			continue
		}
		if len(t.rows) >= MaxImportRows {
			return nil, apperr.Invalid("file", "The file has more than 5,000 rows. Split it.")
		}
		t.rows = append(t.rows, rec)
	}
	if t.cols == nil {
		return nil, apperr.Invalid("file", "The file is empty. Its first line must name the columns.")
	}
	for i, h := range t.cols {
		switch {
		case !slices.Contains(allowed, h):
			return nil, apperr.Invalid("file", fmt.Sprintf("The column %q is not known. The columns are: %s.", h, strings.Join(allowed, ", ")))
		case slices.Index(t.cols, h) != i:
			return nil, apperr.Invalid("file", fmt.Sprintf("The column %q is there twice.", h))
		}
	}
	for _, h := range required {
		if !slices.Contains(t.cols, h) {
			return nil, apperr.Invalid("file", fmt.Sprintf("The file needs a %q column.", h))
		}
	}
	return &t, nil
}

func errorsOf(err error) (column, msg string) {
	var ae *apperr.Error
	if errors.As(err, &ae) {
		for k, v := range ae.Fields {
			return k, v
		}
		return "", ae.Message
	}
	return "", "This row could not be saved: it conflicts with data already there."
}

// importRun runs apply for every row in one transaction, each in a
// savepoint so that a row in error is listed and the rest still checked. It
// commits only a real run without errors, and writes the audit record then.
func (s *Service) importRun(ctx context.Context, c access.Caller, org uuid.UUID, t *csvTable, dryRun, acknowledgeSecrets bool, action string,
	apply func(ctx context.Context, tx pgx.Tx, row []string) (string, error)) (*ImportResult, error) {
	res := &ImportResult{DryRun: dryRun, Rows: len(t.rows), Errors: []ImportError{}}
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		for i, row := range t.rows {
			sp, err := tx.Begin(ctx)
			if err != nil {
				return err
			}
			outcome, err := apply(ctx, sp, row)
			if err != nil {
				_ = sp.Rollback(ctx)
				if ctx.Err() != nil {
					return ctx.Err()
				}
				if len(res.Errors) < maxImportErrors {
					col, msg := errorsOf(err)
					res.Errors = append(res.Errors, ImportError{Row: i + 1, Column: col, Message: msg})
				}
				continue
			}
			if err := sp.Commit(ctx); err != nil {
				return err
			}
			switch outcome {
			case assets.ImportCreated:
				res.Created++
			case assets.ImportUpdated:
				res.Updated++
			default:
				res.Unchanged++
			}
		}
		if dryRun || len(res.Errors) > 0 {
			return errRolledBack
		}
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(),
			Details: map[string]any{"rows": res.Rows, "created": res.Created, "updated": res.Updated, "unchanged": res.Unchanged, "acknowledgedSecrets": acknowledgeSecrets}})
	})
	switch {
	case errors.Is(err, errRolledBack):
	case err != nil:
		return nil, err
	default:
		res.Applied = true
	}
	if len(res.Errors) > 0 {
		// Nothing was done for a row in error, nor for the others.
		res.Applied = false
	}
	return res, nil
}

// ---------------------------------------------------------------------------
// Contacts
// ---------------------------------------------------------------------------

var contactColumnsCSV = []string{"id", "site", "name", "job_title", "email", "office_phone", "mobile_phone", "note", "priority", "emergency"}

func (s *Service) siteNames(ctx context.Context, tx pgx.Tx, org uuid.UUID) (map[string]uuid.UUID, error) {
	rows, err := tx.Query(ctx, `SELECT id, name FROM sites WHERE organization_id = $1`, org)
	if err != nil {
		return nil, err
	}
	defer rows.Close()
	out := map[string]uuid.UUID{}
	for rows.Next() {
		var id uuid.UUID
		var name string
		if err := rows.Scan(&id, &name); err != nil {
			return nil, err
		}
		out[strings.ToLower(name)] = id
	}
	return out, rows.Err()
}

func parseYesNo(col, s string) (bool, bool, error) {
	switch strings.ToLower(s) {
	case "":
		return false, false, nil
	case "yes", "y", "true", "1":
		return true, true, nil
	case "no", "n", "false", "0":
		return false, true, nil
	}
	return false, false, apperr.Invalid(col, "Use yes or no.")
}

// ImportContacts imports contacts from CSV. The columns are id, site (a
// site's name; empty for the organization's own), name, job_title, email,
// office_phone, mobile_phone, note, priority and emergency.
func (s *Service) ImportContacts(ctx context.Context, c access.Caller, org uuid.UUID, data []byte, dryRun, acknowledgeSecrets bool) (*ImportResult, error) {
	if err := s.importAllowed(ctx, c, org); err != nil {
		return nil, err
	}
	t, err := parseCSV(data, contactColumnsCSV)
	if err != nil {
		return nil, err
	}
	var sites map[string]uuid.UUID
	return s.importRun(ctx, c, org, t, dryRun, acknowledgeSecrets, "contact.import", func(ctx context.Context, tx pgx.Tx, row []string) (string, error) {
		if sites == nil {
			var err error
			if sites, err = s.siteNames(ctx, tx, org); err != nil {
				return "", err
			}
		}
		f := contactFields{name: t.cell(row, "name"), jobTitle: t.cell(row, "job_title"), email: t.cell(row, "email"),
			officePhone: t.cell(row, "office_phone"), mobilePhone: t.cell(row, "mobile_phone"), note: t.cell(row, "note"), priority: t.cell(row, "priority")}
		emergency, hasEmergency, err := parseYesNo("emergency", t.cell(row, "emergency"))
		if err != nil {
			return "", err
		}
		f.emergency = emergency
		var site *uuid.UUID
		if name := t.cell(row, "site"); name != "" {
			id, ok := sites[strings.ToLower(name)]
			if !ok {
				return "", apperr.Invalid("site", "This organization has no site with this name.")
			}
			site = &id
		}
		if raw := t.cell(row, "id"); raw != "" {
			id, err := uuid.Parse(raw)
			if err != nil {
				return "", apperr.Invalid("id", "This is not an ID from an export.")
			}
			return s.updateImportedContact(ctx, tx, org, id, site, f, hasEmergency, acknowledgeSecrets)
		}
		return s.createImportedContact(ctx, tx, org, site, f, acknowledgeSecrets)
	})
}

func (s *Service) importAllowed(ctx context.Context, c access.Caller, org uuid.UUID) error {
	if err := s.visibleLevel(ctx, c, org, nil); err != nil {
		return err
	}
	return c.Require(rbac.PermDocManage, rbac.Org(org))
}

func (s *Service) createImportedContact(ctx context.Context, tx pgx.Tx, org uuid.UUID, site *uuid.UUID, f contactFields, acknowledgeSecrets bool) (string, error) {
	f.clean()
	if err := f.check(); err != nil {
		return "", err
	}
	if err := secrettext.ImportProblem("note", "", f.note, acknowledgeSecrets); err != nil {
		return "", err
	}
	if err := lockLevel(ctx, tx, org, site); err != nil {
		return "", err
	}
	var n int
	if err := tx.QueryRow(ctx, `SELECT count(*) FROM contacts WHERE organization_id = $1 AND site_id IS NOT DISTINCT FROM $2`, org, site).Scan(&n); err != nil {
		return "", err
	}
	if n >= MaxContactsAtLevel {
		return "", apperr.Conflict("too_many_contacts", "This already has 1,000 contacts, the most one organization or site can have.")
	}
	if f.priority == PriorityPrimary {
		if _, err := demotePrimary(ctx, tx, org, site, uuid.Nil); err != nil {
			return "", err
		}
	}
	if _, err := tx.Exec(ctx, `INSERT INTO contacts (organization_id, site_id, name, job_title, email, office_phone, mobile_phone, note, priority, emergency)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10)`,
		org, site, f.name, f.jobTitle, f.email, f.officePhone, f.mobilePhone, f.note, f.priority, f.emergency); err != nil {
		return "", mapContactWriteError(err)
	}
	return assets.ImportCreated, nil
}

func (s *Service) updateImportedContact(ctx context.Context, tx pgx.Tx, org, id uuid.UUID, site *uuid.UUID, in contactFields, hasEmergency, acknowledgeSecrets bool) (string, error) {
	var curSite *uuid.UUID
	err := tx.QueryRow(ctx, `SELECT site_id FROM contacts WHERE id = $1 AND organization_id = $2`, id, org).Scan(&curSite)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", apperr.Invalid("id", "No contact with this ID in this organization.")
	}
	if err != nil {
		return "", err
	}
	if site != nil && (curSite == nil || *curSite != *site) {
		return "", apperr.Invalid("site", "An import cannot move a contact to another site.")
	}
	if err := lockLevel(ctx, tx, org, curSite); err != nil {
		return "", err
	}
	locked, err := scanContact(tx.QueryRow(ctx, `SELECT `+contactColumns+contactFrom+` WHERE c.id = $1 FOR UPDATE OF c`, id))
	if err != nil {
		return "", err
	}
	before := locked.fields()
	f := before
	set := func(dst *string, v string) {
		if v != "" {
			*dst = v
		}
	}
	set(&f.name, in.name)
	set(&f.jobTitle, in.jobTitle)
	set(&f.email, in.email)
	set(&f.officePhone, in.officePhone)
	set(&f.mobilePhone, in.mobilePhone)
	set(&f.note, in.note)
	set(&f.priority, in.priority)
	if hasEmergency {
		f.emergency = in.emergency
	}
	f.clean()
	if err := f.check(); err != nil {
		return "", err
	}
	if len(f.changed(before)) == 0 {
		return assets.ImportUnchanged, nil
	}
	if err := secrettext.ImportProblem("note", before.note, f.note, acknowledgeSecrets); err != nil {
		return "", err
	}
	if f.priority == PriorityPrimary && before.priority != PriorityPrimary {
		if _, err := demotePrimary(ctx, tx, org, curSite, id); err != nil {
			return "", err
		}
	}
	if _, err := tx.Exec(ctx, `UPDATE contacts SET name = $2, job_title = $3, email = $4, office_phone = $5, mobile_phone = $6,
		note = $7, priority = $8, emergency = $9 WHERE id = $1`,
		id, f.name, f.jobTitle, f.email, f.officePhone, f.mobilePhone, f.note, f.priority, f.emergency); err != nil {
		return "", mapContactWriteError(err)
	}
	return assets.ImportUpdated, nil
}

// ---------------------------------------------------------------------------
// Assets
// ---------------------------------------------------------------------------

func assetColumnsCSV() []string {
	return append([]string{"id", "site", "kind", "status", "notes"}, assets.ExportFields()...)
}

// ImportAssets imports assets from CSV: id, site (a site's name), kind,
// status, notes and the asset fields (name, manufacturer, model,
// serial_number, sku, chassis_type, asset_tag, smbios_uuid, purchase_date,
// warranty_expiry, warranty_status, os_eol_date). Values are a person's, kept
// beside the agent's; a row never clears a field and never writes the
// agent's.
func (s *Service) ImportAssets(ctx context.Context, c access.Caller, org uuid.UUID, data []byte, dryRun, acknowledgeSecrets bool) (*ImportResult, error) {
	if err := s.importAllowed(ctx, c, org); err != nil {
		return nil, err
	}
	cols := assetColumnsCSV()
	t, err := parseCSV(data, cols)
	if err != nil {
		return nil, err
	}
	var sites map[string]uuid.UUID
	return s.importRun(ctx, c, org, t, dryRun, acknowledgeSecrets, "asset.import", func(ctx context.Context, tx pgx.Tx, row []string) (string, error) {
		if sites == nil {
			var err error
			if sites, err = s.siteNames(ctx, tx, org); err != nil {
				return "", err
			}
		}
		r := assets.ImportRow{Kind: t.cell(row, "kind"), Status: t.cell(row, "status"), Notes: t.cell(row, "notes"), AcknowledgeSecrets: acknowledgeSecrets, Fields: map[string]string{}}
		for _, f := range assets.ExportFields() {
			r.Fields[f] = t.cell(row, f)
		}
		if name := t.cell(row, "site"); name != "" {
			id, ok := sites[strings.ToLower(name)]
			if !ok {
				return "", apperr.Invalid("site", "This organization has no site with this name.")
			}
			r.SiteID = id
		}
		if raw := t.cell(row, "id"); raw != "" {
			id, err := uuid.Parse(raw)
			if err != nil {
				return "", apperr.Invalid("id", "This is not an ID from an export.")
			}
			r.ID = &id
		} else if r.SiteID == uuid.Nil {
			return "", apperr.Invalid("site", "Name the site this asset is at.")
		}
		return assets.ApplyImportRow(ctx, tx, c, org, r)
	})
}

// ---------------------------------------------------------------------------
// Export
// ---------------------------------------------------------------------------

// ExportContacts writes an organization's contacts as CSV, with the IDs an
// import updates by. It is recorded as a documentation export.
func (s *Service) ExportContacts(ctx context.Context, c access.Caller, org uuid.UUID, w io.Writer) error {
	if err := s.listScope(ctx, c, org, nil); err != nil {
		return err
	}
	var rows [][]string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := tx.Query(ctx, `SELECT c.id, coalesce(s.name, ''), c.name, c.job_title, c.email, c.office_phone, c.mobile_phone, c.note, c.priority, c.emergency
			FROM contacts c LEFT JOIN sites s ON s.id = c.site_id WHERE c.organization_id = $1 ORDER BY s.name NULLS FIRST, c.name, c.id`, org)
		if err != nil {
			return err
		}
		defer r.Close()
		for r.Next() {
			var id uuid.UUID
			var site, name, title, email, office, mobile, note, prio string
			var emergency bool
			if err := r.Scan(&id, &site, &name, &title, &email, &office, &mobile, &note, &prio, &emergency); err != nil {
				return err
			}
			yn := "no"
			if emergency {
				yn = "yes"
			}
			rows = append(rows, []string{id.String(), csvGuard(site), csvGuard(name), csvGuard(title), csvGuard(email), csvGuard(office), csvGuard(mobile), csvGuard(note), prio, yn})
		}
		return r.Err()
	})
	if err != nil {
		return err
	}
	return s.writeExport(ctx, c, org, "contacts", contactColumnsCSV, rows, w)
}

// ExportAssets writes an organization's assets as CSV, each field as its
// effective value, with the IDs an import updates by.
func (s *Service) ExportAssets(ctx context.Context, c access.Caller, org uuid.UUID, w io.Writer) error {
	if err := s.listScope(ctx, c, org, nil); err != nil {
		return err
	}
	var rows [][]string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		r, err := tx.Query(ctx, `SELECT a.id, s.name, a.kind, a.status, a.notes, a.name, a.manufacturer, a.model, a.serial_number, a.sku, a.chassis_type,
			a.asset_tag, a.smbios_uuid, coalesce(to_char(a.purchase_date, 'YYYY-MM-DD'), ''), coalesce(to_char(a.warranty_expiry, 'YYYY-MM-DD'), ''),
			a.warranty_status, coalesce(to_char(a.os_eol_date, 'YYYY-MM-DD'), '')
			FROM assets a JOIN sites s ON s.id = a.site_id WHERE a.organization_id = $1 ORDER BY s.name, lower(a.name), a.id`, org)
		if err != nil {
			return err
		}
		defer r.Close()
		for r.Next() {
			v := make([]string, 17)
			ptrs := make([]any, 17)
			for i := range v {
				ptrs[i] = &v[i]
			}
			if err := r.Scan(ptrs...); err != nil {
				return err
			}
			for i := 1; i < len(v); i++ {
				v[i] = csvGuard(v[i])
			}
			rows = append(rows, v)
		}
		return r.Err()
	})
	if err != nil {
		return err
	}
	return s.writeExport(ctx, c, org, "assets", assetColumnsCSV(), rows, w)
}

// writeExport records the export in its own short transaction, before
// anything is sent, and then writes the CSV.
func (s *Service) writeExport(ctx context.Context, c access.Caller, org uuid.UUID, kind string, cols []string, rows [][]string, w io.Writer) error {
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return s.audit.Write(ctx, tx, audit.Event{Actor: c.Actor, Action: "doc.export", Outcome: audit.Success, OrganizationID: org,
			TargetType: "organization", TargetID: org.String(), Details: map[string]any{"kind": kind, "count": len(rows)}})
	})
	if err != nil {
		return err
	}
	cw := csv.NewWriter(w)
	if err := cw.Write(cols); err != nil {
		return err
	}
	if err := cw.WriteAll(rows); err != nil {
		return err
	}
	cw.Flush()
	return cw.Error()
}
