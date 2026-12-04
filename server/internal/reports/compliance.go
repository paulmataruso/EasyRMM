package reports

import (
	"context"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/rollup"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Compliance report (ADR-0078, section 7): one row per computer with stored results, counted as the site card and the
// Devices list count them (the organization's selected packs, the organization's freshness window, the shared score).
// It reads stored results and starts no scan.

var complianceReport = definition{
	title:         "Compliance",
	perm:          rbac.PermComplianceView,
	privateSearch: true,
	columns: []Column{
		{"organization", "Organization", TypeText},
		{"site", "Site", TypeText},
		{"device", "Device", TypeText},
		{"platform", "Platform", TypeText},
		{"results", "Results", TypeNumber},
		{"meets", "Meet", TypeNumber},
		{"doesNotMeet", "Do not meet", TypeNumber},
		{"cannotTell", "Cannot tell", TypeNumber},
		{"stale", "Too old to count", TypeNumber},
		{"score", "Score", TypePercent},
		{"checkedAt", "Newest result", TypeTime},
	},
	run: func(ctx context.Context, tx pgx.Tx, q Query, out emit) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.organization_id, d.site_id, o.name, st.name, d.name, d.platform,
				r.control_id, r.state, r.checked_at, coalesce(s.freshness_days, 30)
			FROM devices d`+fromSQL+`
			JOIN compliance_results r ON r.device_id = d.id
			JOIN compliance_org_settings s ON s.organization_id = d.organization_id AND s.enabled
			WHERE `+scopeSQL+` AND `+compliance.SelectedSQL+`
			  AND ($4 = '' OR lower(d.name) LIKE $4 ESCAPE '\' OR lower(d.hostname) LIKE $4 ESCAPE '\')
			ORDER BY lower(o.name), o.id, lower(st.name), st.id, lower(d.name), d.id, r.control_id`,
			nullID(q.OrganizationID), nullID(q.SiteID), q.Platform, likePattern(q.Search))
		if err != nil {
			return err
		}
		defer rows.Close()
		type acc struct {
			org, site                 uuid.UUID
			orgName, siteName, device string
			platform                  string
			fresh                     time.Duration
			items                     []rollup.Item
			meets, fails, unsure      int
			stale                     int
			newest                    time.Time
		}
		var cur *acc
		var curID uuid.UUID
		now := time.Now()
		flush := func() bool {
			if cur == nil {
				return true
			}
			score := rollup.ScoreOf(cur.items, now, cur.fresh).View()
			var pct any
			if score.Percent != nil {
				pct = *score.Percent
			}
			row := []any{cur.orgName, cur.siteName, cur.device, platformName(cur.platform), len(cur.items), cur.meets, cur.fails, cur.unsure, cur.stale, pct, timeOrNil(&cur.newest)}
			return out(cur.org, cur.site, row)
		}
		for rows.Next() {
			var id, org, site uuid.UUID
			var orgName, siteName, name, platform, control string
			var res rollup.Result
			var days int
			if err := rows.Scan(&id, &org, &site, &orgName, &siteName, &name, &platform, &control, &res.State, &res.CheckedAt, &days); err != nil {
				return err
			}
			if cur == nil || id != curID {
				if !flush() {
					return nil
				}
				cur, curID = &acc{org: org, site: site, orgName: orgName, siteName: siteName, device: name, platform: platform, fresh: time.Duration(days) * 24 * time.Hour}, id
			}
			cur.items = append(cur.items, rollup.Item{ID: control, Weight: 1, Result: res})
			if res.CheckedAt.After(cur.newest) {
				cur.newest = res.CheckedAt
			}
			st := rollup.EffectiveState(res, now, cur.fresh)
			if st == compliance.StateStale {
				cur.stale++
				continue
			}
			switch compliance.ResultWord(st) {
			case compliance.WordMeets:
				cur.meets++
			case compliance.WordDoesNotMeet:
				cur.fails++
			default:
				cur.unsure++
			}
		}
		if err := rows.Err(); err != nil {
			return err
		}
		flush()
		return nil
	},
}

// Per-disk report (ADR-0065): one row per disk, as the device's Disks tab judges it. Disks no longer listed by their
// agent are left out.

var disksReport = definition{
	title:         "Disks",
	perm:          rbac.PermDeviceView,
	privateSearch: true,
	columns: []Column{
		{"organization", "Organization", TypeText},
		{"site", "Site", TypeText},
		{"device", "Device", TypeText},
		{"platform", "Platform", TypeText},
		{"disk", "Disk", TypeText},
		{"model", "Model", TypeText},
		{"serial", "Serial number", TypeText},
		{"health", "Health", TypeText},
		{"reason", "Why", TypeText},
		{"temperature", "Temperature (C)", TypeNumber},
		{"wear", "Wear (%)", TypeNumber},
		{"powerOnHours", "Power-on hours", TypeNumber},
		{"selfTest", "Last self-test", TypeText},
		{"readAt", "Read", TypeTime},
	},
	run: func(ctx context.Context, tx pgx.Tx, q Query, out emit) error {
		rows, err := tx.Query(ctx, `SELECT d.organization_id, d.site_id, o.name, st.name, d.name, d.platform,
				h.name, h.model, h.serial, easyrmm_disk_state(h.missing_since, h.state, h.judged_level, h.judged_at),
				coalesce(nullif(h.judged_detail, ''), h.detail),
				(jsonb_path_query_first(h.facts, '$[*] ? (@.name == "temperature").value') #>> '{}')::numeric,
				(jsonb_path_query_first(h.facts, '$[*] ? (@.name == "wear").value') #>> '{}')::numeric,
				(jsonb_path_query_first(h.facts, '$[*] ? (@.name == "powerOnHours").value') #>> '{}')::numeric,
				(jsonb_path_query_first(h.facts, '$[*] ? (@.name == "selfTest").value') #>> '{}')::int,
				h.read_at
			FROM device_disk_health h JOIN devices d ON d.id = h.device_id`+fromSQL+`
			WHERE `+scopeSQL+` AND h.missing_since IS NULL
			  AND ($4 = '' OR lower(d.name) LIKE $4 ESCAPE '\' OR lower(d.hostname) LIKE $4 ESCAPE '\')
			ORDER BY lower(o.name), o.id, lower(st.name), st.id, lower(d.name), d.id, h.name, h.disk_key`,
			nullID(q.OrganizationID), nullID(q.SiteID), q.Platform, likePattern(q.Search))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var org, site uuid.UUID
			var orgName, siteName, device, platform, disk, model, serial, state, detail string
			var temp, wear, hours *float64
			var selfTest *int
			var readAt time.Time
			if err := rows.Scan(&org, &site, &orgName, &siteName, &device, &platform, &disk, &model, &serial, &state, &detail,
				&temp, &wear, &hours, &selfTest, &readAt); err != nil {
				return err
			}
			var st any
			switch {
			case selfTest == nil:
			case *selfTest == 0:
				st = "Passed"
			case *selfTest == 1:
				st = "Failed"
			}
			row := []any{orgName, siteName, device, platformName(platform), disk, model, serial, state, detail, floatOrNil(temp), floatOrNil(wear), floatOrNil(hours), st, readAt}
			if !out(org, site, row) {
				return nil
			}
		}
		return rows.Err()
	},
}

func floatOrNil(f *float64) any {
	if f == nil {
		return nil
	}
	return *f
}
