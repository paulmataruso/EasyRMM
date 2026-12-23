package reports

import (
	"bytes"
	"cmp"
	"context"
	"errors"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/devicecounts"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Monthly device counts for billing (ADR-0122), from the facts recorded while
// each month ran. There is no price and no estimate here: a month that was
// not recorded says so and has no counts.

// BreakdownSite gives the report one row for each site instead of one for
// each organization.
const BreakdownSite = "site"

const monthLayout = "2006-01"

// lastFullMonth is the month the report shows when none is chosen.
func lastFullMonth(now time.Time) string {
	return devicecounts.Month(now).AddDate(0, -1, 0).Format(monthLayout)
}

type deviceCount struct {
	org, site                             uuid.UUID
	orgName, siteName                     string
	enrolled, checkedIn                   int
	workstations, servers                 int
	windows, linux, macos, otherPlatforms int
}

func (n *deviceCount) add(platform, kind string, checkedIn bool) {
	n.enrolled++
	if checkedIn {
		n.checkedIn++
	}
	if kind == "server" {
		n.servers++
	} else {
		n.workstations++
	}
	switch platform {
	case "windows":
		n.windows++
	case "linux":
		n.linux++
	case "macos":
		n.macos++
	default:
		n.otherPlatforms++
	}
}

var deviceCountsReport = definition{
	title: "Monthly device counts",
	perm:  rbac.PermDeviceView,
	columns: []Column{
		{"month", "Month (UTC)", TypeText},
		{"organization", "Organization", TypeText},
		{"site", "Site", TypeText},
		{"enrolled", "Devices enrolled", TypeNumber},
		{"checkedIn", "Checked in", TypeNumber},
		{"workstations", "Workstations", TypeNumber},
		{"servers", "Servers", TypeNumber},
		{"windows", "Windows", TypeNumber},
		{"linux", "Linux", TypeNumber},
		{"macos", "macOS", TypeNumber},
		{"otherOs", "Other OS", TypeNumber},
		{"record", "Record", TypeText},
	},
	run: runDeviceCounts,
}

func runDeviceCounts(ctx context.Context, tx pgx.Tx, q Query, out emit) error {
	month, err := time.Parse(monthLayout, q.Month)
	if err != nil {
		return err
	}
	current := devicecounts.Month(q.view.now)
	if month.After(current) {
		return apperr.Invalid("month", "That month has not started yet.")
	}
	record, recorded := "", true
	var from time.Time
	err = tx.QueryRow(ctx, `SELECT recorded_from FROM device_count_months WHERE month = $1`, month).Scan(&from)
	switch {
	case month.Before(devicecounts.Oldest(q.view.now)):
		record, recorded = "No longer kept", false
	case errors.Is(err, pgx.ErrNoRows):
		record, recorded = "Not recorded", false
	case err != nil:
		return err
	// Recording began after the month's first day: devices removed before
	// then are missing from it.
	case from.UTC().After(month.AddDate(0, 0, 1)):
		record = "Recorded from " + from.UTC().Format(time.DateOnly)
	case month.Equal(current):
		record = "So far"
	default:
		record = "Complete"
	}

	bySite := q.Breakdown == BreakdownSite
	groups := map[[2]uuid.UUID]*deviceCount{}
	var order []*deviceCount
	seen := map[uuid.UUID]bool{}
	group := func(org, site uuid.UUID, orgName, siteName string) *deviceCount {
		if !bySite {
			site, siteName = uuid.Nil, "All sites"
		}
		key := [2]uuid.UUID{org, site}
		n := groups[key]
		if n == nil {
			n = &deviceCount{org: org, site: site, orgName: orgName, siteName: siteName}
			groups[key] = n
			order = append(order, n)
		}
		seen[org] = true
		return n
	}
	if recorded {
		rows, err := tx.Query(ctx, `SELECT organization_id, site_id, organization_name, site_name, platform, role, agent_role, os_description, checked_in
			FROM device_months
			WHERE month = $1 AND ($2::uuid IS NULL OR organization_id = $2) AND ($3::uuid IS NULL OR site_id = $3)
			ORDER BY lower(organization_name), organization_id, lower(site_name), site_id`,
			month, nullID(q.OrganizationID), nullID(q.SiteID))
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var org, site uuid.UUID
			var orgName, siteName, platform, osDesc string
			var role, agentRole *string
			var checkedIn bool
			if err := rows.Scan(&org, &site, &orgName, &siteName, &platform, &role, &agentRole, &osDesc, &checkedIn); err != nil {
				return err
			}
			// A row the caller may not see is not added into a total either.
			if q.view.allowed(org, site) {
				group(org, site, orgName, siteName).add(platform, devices.Kind(role, agentRole, osDesc, platform), checkedIn)
			}
		}
		if err := rows.Err(); err != nil {
			return err
		}
		rows.Close()
	}

	// Organizations with nothing to count still get a line: zero devices, or
	// that the month was not recorded.
	rows, err := tx.Query(ctx, `SELECT o.id, o.name, s.id, s.name FROM organizations o JOIN sites s ON s.organization_id = o.id
		WHERE o.created_at < $1 AND s.kind <> 'quick_assist' AND ($2::uuid IS NULL OR o.id = $2) AND ($3::uuid IS NULL OR s.id = $3)
		ORDER BY lower(o.name), o.id, lower(s.name), s.id`,
		month.AddDate(0, 1, 0), nullID(q.OrganizationID), nullID(q.SiteID))
	if err != nil {
		return err
	}
	defer rows.Close()
	var empty []*deviceCount
	for rows.Next() {
		n := &deviceCount{}
		if err := rows.Scan(&n.org, &n.orgName, &n.site, &n.siteName); err != nil {
			return err
		}
		if q.view.allowed(n.org, n.site) {
			empty = append(empty, n)
		}
	}
	if err := rows.Err(); err != nil {
		return err
	}
	for _, e := range empty {
		if !seen[e.org] {
			if !bySite {
				group(e.org, e.site, e.orgName, e.siteName)
			} else {
				// One line for the organization, not one for each empty site.
				seen[e.org] = true
				order = append(order, &deviceCount{org: e.org, orgName: e.orgName, siteName: "All sites"})
			}
		}
	}
	slices.SortStableFunc(order, func(a, b *deviceCount) int {
		return cmp.Or(cmp.Compare(strings.ToLower(a.orgName), strings.ToLower(b.orgName)), bytes.Compare(a.org[:], b.org[:]))
	})

	for _, n := range order {
		row := []any{q.Month, n.orgName, n.siteName}
		for _, v := range []int{n.enrolled, n.checkedIn, n.workstations, n.servers, n.windows, n.linux, n.macos, n.otherPlatforms} {
			if recorded {
				row = append(row, v)
			} else {
				row = append(row, nil)
			}
		}
		row = append(row, record)
		if !out(n.org, n.site, row) {
			break
		}
	}
	return nil
}
