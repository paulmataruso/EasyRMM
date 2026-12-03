package assets

import (
	"context"
	"errors"
	"slices"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrettext"
)

// ImportRow is one asset of a CSV import (ADR-0066, slice 6). An empty
// value leaves what is there: a row never clears a field, and never writes
// the agent's value, only a person's.
type ImportRow struct {
	// ID, when given, is the asset to update; else a new one is made at
	// SiteID.
	ID           *uuid.UUID
	SiteID       uuid.UUID
	Kind, Status string
	Notes        string
	// AcknowledgeSecrets imports notes whose lines look like secrets.
	AcknowledgeSecrets bool
	// Fields are manual values by field name.
	Fields map[string]string
}

// Outcomes of ApplyImportRow.
const (
	ImportCreated   = "created"
	ImportUpdated   = "updated"
	ImportUnchanged = "unchanged"
)

// ApplyImportRow creates or updates one asset in the caller's transaction,
// which an import runs as a whole, and writes no audit record of its own:
// the import records its counts once. It checks doc.manage at the asset's
// site. A serial number already recorded in the organization is refused,
// since a row cannot confirm it.
func ApplyImportRow(ctx context.Context, tx pgx.Tx, c access.Caller, org uuid.UUID, row ImportRow) (string, error) {
	in := map[string]*string{}
	for k, v := range row.Fields {
		in[k] = &v
	}
	fields, err := checkFields(in)
	if err != nil {
		return "", err
	}
	notes, err := checkNotes(row.Notes)
	if err != nil {
		return "", err
	}
	f := apperr.Fields{}
	f.Check(row.Kind == "" || slices.Contains(Kinds, row.Kind), "kind", "Unknown kind.")
	f.Check(row.Status == "" || slices.Contains(Statuses, row.Status), "status", "Unknown status.")
	if err := f.Err(); err != nil {
		return "", err
	}
	if row.ID == nil {
		if err := secrettext.ImportProblem("notes", "", notes, row.AcknowledgeSecrets); err != nil {
			return "", err
		}
		return createImported(ctx, tx, c, org, row, notes, fields)
	}
	return updateImported(ctx, tx, c, org, row, notes, fields)
}

func createImported(ctx context.Context, tx pgx.Tx, c access.Caller, org uuid.UUID, row ImportRow, notes string, fields map[string]string) (string, error) {
	if err := c.Require(rbac.PermDocManage, rbac.Site(org, row.SiteID)); err != nil {
		return "", err
	}
	kind, status := row.Kind, row.Status
	if kind == "" {
		kind = "workstation"
	}
	if status == "" {
		status = "in_use"
	}
	if dup, err := duplicateSerial(ctx, tx, org, uuid.Nil, fields["serial_number"]); err != nil {
		return "", err
	} else if dup {
		return "", apperr.Invalid("serial_number", "An asset with this serial number is already recorded.")
	}
	var by *uuid.UUID
	if c.Actor.Type == audit.ActorUser {
		by = &c.Actor.ID
	}
	var id uuid.UUID
	if err := tx.QueryRow(ctx, `INSERT INTO assets (organization_id, site_id, kind, status, notes, created_by) VALUES ($1, $2, $3, $4, $5, $6) RETURNING id`,
		org, row.SiteID, kind, status, notes, by).Scan(&id); err != nil {
		return "", err
	}
	for name, v := range fields {
		if v != "" {
			if err := setManual(ctx, tx, c, id, org, name, v); err != nil {
				return "", err
			}
		}
	}
	if err := refresh(ctx, tx, id); err != nil {
		return "", err
	}
	return ImportCreated, nil
}

func updateImported(ctx context.Context, tx pgx.Tx, c access.Caller, org uuid.UUID, row ImportRow, notes string, fields map[string]string) (string, error) {
	id := *row.ID
	var site uuid.UUID
	var kind, status, curNotes string
	err := tx.QueryRow(ctx, `SELECT site_id, kind, status, notes FROM assets WHERE id = $1 AND organization_id = $2 FOR UPDATE`, id, org).Scan(&site, &kind, &status, &curNotes)
	if errors.Is(err, pgx.ErrNoRows) {
		return "", apperr.Invalid("id", "No asset with this ID in this organization.")
	}
	if err != nil {
		return "", err
	}
	if err := c.Require(rbac.PermDocManage, rbac.Site(org, site)); err != nil {
		return "", err
	}
	if row.SiteID != uuid.Nil && row.SiteID != site {
		return "", apperr.Invalid("site", "An import cannot move an asset to another site.")
	}
	changed := false
	if row.Kind != "" && row.Kind != kind {
		changed = true
		if _, err := tx.Exec(ctx, `UPDATE assets SET kind = $2 WHERE id = $1`, id, row.Kind); err != nil {
			return "", err
		}
	}
	if row.Status != "" && row.Status != status {
		changed = true
		if _, err := tx.Exec(ctx, `UPDATE assets SET status = $2 WHERE id = $1`, id, row.Status); err != nil {
			return "", err
		}
	}
	if notes != "" && notes != curNotes {
		if err := secrettext.ImportProblem("notes", curNotes, notes, row.AcknowledgeSecrets); err != nil {
			return "", err
		}
		changed = true
		if _, err := tx.Exec(ctx, `UPDATE assets SET notes = $2 WHERE id = $1`, id, notes); err != nil {
			return "", err
		}
	}
	manual := map[string]string{}
	rows, err := tx.Query(ctx, `SELECT field, value FROM asset_field_values WHERE asset_id = $1 AND source = 'manual'`, id)
	if err != nil {
		return "", err
	}
	for rows.Next() {
		var k, v string
		if err := rows.Scan(&k, &v); err != nil {
			rows.Close()
			return "", err
		}
		manual[k] = v
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return "", err
	}
	touched := false
	for name, v := range fields {
		if v == "" || manual[name] == v {
			continue
		}
		if name == "serial_number" {
			if dup, err := duplicateSerial(ctx, tx, org, id, v); err != nil {
				return "", err
			} else if dup {
				return "", apperr.Invalid("serial_number", "An asset with this serial number is already recorded.")
			}
		}
		if err := setManual(ctx, tx, c, id, org, name, v); err != nil {
			return "", err
		}
		touched = true
	}
	if touched {
		changed = true
		if err := refresh(ctx, tx, id); err != nil {
			return "", err
		}
	}
	if !changed {
		return ImportUnchanged, nil
	}
	return ImportUpdated, nil
}

// ExportFields are the manual-or-effective columns of an asset export, in
// the order of the catalog.
func ExportFields() []string {
	out := make([]string, 0, len(Catalog))
	for _, f := range Catalog {
		out = append(out, f.Name)
	}
	return out
}
