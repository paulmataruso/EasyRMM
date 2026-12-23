//go:build integration

package reports

import (
	"crypto/rand"
	"log/slog"
	"reflect"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devicecounts"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// enrolled adds a device enrolled at a moment, last seen at another.
func (f *fixture) enrolled(org, site uuid.UUID, name, platform, osDesc string, at time.Time, seen *time.Time) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, os_description, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, $4, $5, $6, $7, $8) RETURNING id`, org, site, name, platform, osDesc, key, at, seen)
}

func (f *fixture) counts(c access.Caller, q Query) [][]any {
	f.t.Helper()
	rep, err := f.svc.Run(f.ctx, c, "device-counts", q, PreviewRows)
	if err != nil {
		f.t.Fatal(err)
	}
	return columns(rep, "organization", "site", "enrolled", "checkedIn", "workstations", "servers", "record")
}

func TestDeviceCountsReport(t *testing.T) {
	f := newFixture(t)
	now := time.Now().UTC()
	this := devicecounts.Month(now)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	f.exec(`UPDATE organizations SET created_at = $1`, this.AddDate(-2, 0, 0))
	month := func(n int) string { return this.AddDate(0, n, 0).Format(monthLayout) }
	record := func() {
		if err := devicecounts.New(f.db, slog.Default()).Record(f.ctx); err != nil {
			t.Fatal(err)
		}
	}

	// Nothing was recorded before the feature: no counts, not zeros.
	got := f.counts(admin, Query{Month: month(-1)})
	want := [][]any{{"Acme", "All sites", nil, nil, nil, nil, "Not recorded"}, {"Globex", "All sites", nil, nil, nil, nil, "Not recorded"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("not recorded: %v", got)
	}

	// The month boundary is midnight UTC: the last second of a month and the
	// first of the next are two months.
	last, first := this.Add(-time.Second), this
	before := this.AddDate(0, -1, 0)
	old := f.enrolled(f.acme, f.hq, "OLD", "windows", "Windows 11 Pro", last, &last)
	web := f.enrolled(f.acme, f.branch, "WEB", "linux", "Debian GNU/Linux 13", first, nil)
	f.exec(`INSERT INTO device_count_months (month, recorded_from) VALUES ($1::date, $2)`, before, before)
	got = f.counts(admin, Query{Month: month(-1)})
	want = [][]any{{"Acme", "All sites", 1, 1, 1, 0, "Complete"}, {"Globex", "All sites", 0, 0, 0, 0, "Complete"}}
	if !reflect.DeepEqual(got, want) {
		t.Fatalf("last month: %v", got)
	}

	// The sweep counts a computer nothing happened to; its first check-in of
	// the month marks it, and later ones change nothing.
	record()
	got = f.counts(admin, Query{Month: month(0), OrganizationID: f.acme, Breakdown: BreakdownSite})
	if got[0][1] != "Branch" || got[0][2] != 1 || got[0][3] != 0 || got[1][1] != "HQ" || got[1][2] != 1 || got[1][3] != 0 {
		t.Fatalf("this month by site: %v", got)
	}
	f.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, old)
	f.exec(`UPDATE devices SET agent_last_seen_at = now(), role = 'server' WHERE id = $1`, web)

	// Removed devices stay counted, and a past month does not change.
	f.exec(`DELETE FROM devices WHERE id = $1`, old)
	record()
	rec := f.counts(admin, Query{Month: month(0), OrganizationID: f.acme})
	if len(rec) != 1 || rec[0][2] != 2 || rec[0][3] != 2 || rec[0][4] != 1 || rec[0][5] != 1 {
		t.Fatalf("after removal: %v", rec)
	}
	got = f.counts(admin, Query{Month: month(-1), OrganizationID: f.acme})
	if got[0][2] != 1 {
		t.Fatalf("the past month changed: %v", got)
	}

	// A device that changes organization mid-month counts only in the one it
	// ends the month in, and a sweep after the move does not count it again
	// where it was. The month before stays as it was.
	f.exec(`UPDATE devices SET organization_id = $2, site_id = $3 WHERE id = $1`, web, f.globex, f.plant)
	record()
	got = f.counts(admin, Query{Month: month(0)})
	if got[0][0] != "Acme" || got[0][2] != 1 || got[1][0] != "Globex" || got[1][2] != 1 {
		t.Fatalf("moved: %v", got)
	}
	// A sweep that read the device before the move and wrote after it: the
	// old organization's row comes back, and the sweep's own clean-up drops it.
	f.exec(`INSERT INTO device_months (month, organization_id, device_id, site_id, organization_name, site_name, platform, os_description, checked_in)
		VALUES ($1::date, $2, $3, $4, 'Acme', 'Branch', 'linux', 'Debian GNU/Linux 13', true)`, this, f.acme, web, f.branch)
	record()
	if got = f.counts(admin, Query{Month: month(0), OrganizationID: f.acme}); got[0][2] != 1 {
		t.Fatalf("a raced row: %v", got)
	}
	if got = f.counts(admin, Query{Month: month(-1), OrganizationID: f.acme}); got[0][2] != 1 {
		t.Fatalf("the month before changed: %v", got)
	}

	// Quick Assist's temporary devices are not counted, nor one found to be
	// a replaced or Quick Assist record in the month it was counted.
	temp := f.enrolled(f.globex, f.plant, "TEMP", "windows", "Windows 11", now, &now)
	f.exec(`UPDATE devices SET quick_assist = true WHERE id = $1`, temp)
	twice := f.enrolled(f.globex, f.plant, "TWICE", "windows", "Windows 11", now, &now)
	f.exec(`UPDATE devices SET replaced_at = now() WHERE id = $1`, twice)
	// Nor a device only MeshCentral knows.
	f.device(f.globex, f.plant, "SEEN", "", 0)
	record()
	got = f.counts(admin, Query{Month: month(0), OrganizationID: f.globex})
	if got[0][2] != 1 {
		t.Fatalf("not countable devices: %v", got)
	}

	// Tenancy: an organization's technician sees it alone, whatever is asked
	// for, and a site's only that site.
	tech := f.user("tech@globex.example", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.globex})
	got = f.counts(tech, Query{Month: month(0)})
	if len(got) != 1 || got[0][0] != "Globex" {
		t.Fatalf("tenant: %v", got)
	}
	if got = f.counts(tech, Query{Month: month(0), OrganizationID: f.acme}); len(got) != 0 {
		t.Fatalf("another tenant: %v", got)
	}
	// Branch's one device moved to another organization this month, so Branch
	// counts none; HQ's is not added in.
	branch := f.user("tech@branch.example", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.branch})
	got = f.counts(branch, Query{Month: month(0)})
	if len(got) != 1 || got[0][2] != 0 || got[0][0] != "Acme" {
		t.Fatalf("site scope: %v", got)
	}

	// Rows outside the caller's permissions are not added into a total, even
	// when the data scope lets them through: HQ's device stays out of
	// Branch's none.
	got = f.counts(access.User(branch.Principal, database.System, branch.Actor), Query{Month: month(0)})
	if len(got) != 1 || got[0][0] != "Acme" || got[0][2] != 0 {
		t.Fatalf("permissions: %v", got)
	}

	// The device role's writes reach the facts whoever makes them, and a
	// tenant cannot write them itself.
	scope := database.Scope{Orgs: []uuid.UUID{f.globex}}
	if err := f.db.InTx(f.ctx, scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(f.ctx, `UPDATE devices SET role = 'server' WHERE id = $1`, web); err != nil {
			return err
		}
		tag, err := tx.Exec(f.ctx, `DELETE FROM device_months`)
		if err == nil && tag.RowsAffected() != 0 {
			t.Errorf("a tenant deleted %d facts", tag.RowsAffected())
		}
		return err
	}); err != nil {
		t.Fatal(err)
	}
	got = f.counts(admin, Query{Month: month(0), OrganizationID: f.globex})
	if got[0][5] != 1 {
		t.Fatalf("a tenant's change was not recorded: %v", got)
	}

	// The empty month is the last full one; months past retention are dropped
	// and say so.
	rep, err := f.svc.Export(f.ctx, admin, "device-counts", Query{})
	if err != nil || rep.Rows[0][0] != month(-1) {
		t.Fatalf("default month: %v %v", rep, err)
	}
	if d := f.str(`SELECT details->>'month' FROM audit_log WHERE action = 'report.export' LIMIT 1`); d != month(-1) {
		t.Errorf("audited month %q", d)
	}
	gone := devicecounts.Oldest(now).AddDate(0, -1, 0)
	f.exec(`INSERT INTO device_months (month, organization_id, device_id, site_id, organization_name, site_name, platform, os_description, checked_in)
		VALUES ($1, $2, gen_random_uuid(), $3, 'Acme', 'HQ', 'linux', '', true)`, gone, f.acme, f.hq)
	record()
	if n := f.str(`SELECT count(*)::text FROM device_months WHERE month = $1`, gone); n != "0" {
		t.Errorf("%s facts kept past retention", n)
	}
	f.exec(`UPDATE organizations SET created_at = $1`, gone.AddDate(-1, 0, 0))
	if got = f.counts(admin, Query{Month: gone.Format(monthLayout), OrganizationID: f.acme}); got[0][6] != "No longer kept" {
		t.Errorf("past retention: %v", got)
	}

	for _, q := range []Query{{Month: "2026-13"}, {Month: month(1)}, {Breakdown: "group"}} {
		if _, err := f.svc.Run(f.ctx, admin, "device-counts", q, PreviewRows); err == nil {
			t.Errorf("%+v was accepted", q)
		}
	}
}
