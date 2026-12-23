package reports

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/assets"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Warranty and lifecycle report (ADR-0118): one row per asset linked to a
// device, with the dates its record decides on and where each came from.

var lifecycleReport = definition{
	title:         "Warranty and lifecycle",
	perm:          rbac.PermDocView,
	privateSearch: true,
	columns: []Column{
		{"organization", "Organization", TypeText},
		{"site", "Site", TypeText},
		{"device", "Device", TypeText},
		{"manufacturer", "Manufacturer", TypeText},
		{"model", "Model", TypeText},
		{"serial", "Serial number", TypeText},
		{"warranty", "Warranty", TypeText},
		{"warrantyEnds", "Warranty ends", TypeText},
		{"warrantySource", "Warranty date from", TypeText},
		{"os", "Operating system", TypeText},
		{"support", "OS support", TypeText},
		{"supportEnds", "OS support ends", TypeText},
		{"supportSource", "Support date from", TypeText},
	},
	run: func(ctx context.Context, tx pgx.Tx, q Query, out emit) error {
		rows, err := tx.Query(ctx, `SELECT d.organization_id, d.site_id, o.name, st.name, d.name, d.platform, a.manufacturer, a.model,
				a.serial_number, d.os_description, a.warranty_expiry, a.os_eol_date,
				coalesce((SELECT v.source FROM asset_field_values v WHERE v.asset_id = a.id AND v.field = 'warranty_expiry' AND v.state = 'reported'
					ORDER BY array_position(ARRAY['manual', 'vendor', 'agent'], v.source) LIMIT 1), ''),
				coalesce((SELECT v.source FROM asset_field_values v WHERE v.asset_id = a.id AND v.field = 'os_eol_date' AND v.state = 'reported'
					ORDER BY array_position(ARRAY['manual', 'catalog'], v.source) LIMIT 1), ''),
				EXISTS (SELECT 1 FROM asset_field_values v WHERE v.asset_id = a.id AND v.field = 'os_eol_date' AND v.state = 'unsupported')
			FROM devices d`+fromSQL+` LEFT JOIN assets a ON a.device_id = d.id
			WHERE `+scopeSQL+` AND d.enrolled_at IS NOT NULL
			  AND ($4 = '' OR lower(d.name) LIKE $4 ESCAPE '\' OR lower(d.hostname) LIKE $4 ESCAPE '\')
			ORDER BY lower(o.name), o.id, lower(st.name), st.id, lower(d.name), d.id`,
			nullID(q.OrganizationID), nullID(q.SiteID), q.Platform, likePattern(q.Search))
		if err != nil {
			return err
		}
		defer rows.Close()
		now := time.Now().UTC()
		for rows.Next() {
			var org, site uuid.UUID
			var orgName, siteName, name, platform, osDesc, warrantyFrom, supportFrom string
			var maker, model, serial *string
			var warrantyEnds, supportEnds *time.Time
			var unsupported bool
			if err := rows.Scan(&org, &site, &orgName, &siteName, &name, &platform, &maker, &model, &serial, &osDesc,
				&warrantyEnds, &supportEnds, &warrantyFrom, &supportFrom, &unsupported); err != nil {
				return err
			}
			warranty := orUnknown(assets.WarrantyState(warrantyEnds, now))
			support := map[string]string{"active": "supported", "expiring": "ending", "expired": "ended"}[assets.WarrantyState(supportEnds, now)]
			if support == "" {
				support = "unknown"
				if unsupported {
					support = "unsupported"
				}
			}
			if (q.Warranty != "" && q.Warranty != warranty) || (q.Support != "" && q.Support != support) {
				continue
			}
			if !out(org, site, []any{orgName, siteName, name, deref(maker), deref(model), deref(serial),
				lifecycleWords[warranty], day(warrantyEnds), sourceWords[warrantyFrom], osDesc,
				lifecycleWords[support], day(supportEnds), sourceWords[supportFrom]}) {
				return nil
			}
		}
		return rows.Err()
	},
}

var (
	lifecycleWords = map[string]string{
		"active": "Active", "expiring": "Ending soon", "expired": "Expired", "unknown": "Unknown",
		"supported": "Supported", "ending": "Ending soon", "ended": "Ended", "unsupported": "Unsupported",
	}
	sourceWords = map[string]string{"manual": "Entered by hand", "vendor": "Maker's service", "agent": "The computer", "catalog": "Lifecycle table"}
)

func orUnknown(s string) string {
	if s == "" {
		return "unknown"
	}
	return s
}

func deref(s *string) string {
	if s == nil {
		return ""
	}
	return *s
}

func day(t *time.Time) string {
	if t == nil {
		return ""
	}
	return t.Format(time.DateOnly)
}
