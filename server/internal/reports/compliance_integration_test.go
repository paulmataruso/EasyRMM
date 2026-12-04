//go:build integration

package reports

import (
	"slices"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func TestComplianceReport(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	a := f.device(f.acme, f.hq, "alpha", "windows", time.Minute)
	b := f.device(f.acme, f.hq, "bravo", "linux", time.Minute)
	f.device(f.acme, f.hq, "empty", "linux", time.Minute)
	f.complianceResult(f.acme, a, "c.one", "in_place", "1 day")
	f.complianceResult(f.acme, a, "c.two", "not_in_place", "1 day")
	f.complianceResult(f.acme, a, "c.three", "unknown", "1 day")
	f.complianceResult(f.acme, a, "c.four", "in_place", "90 days")
	f.complianceResult(f.acme, b, "c.one", "in_place", "1 day")

	rep, err := f.svc.Run(f.ctx, admin, "compliance", Query{}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	if got := column(rep, "device"); !slices.Equal(got, []any{"alpha", "bravo"}) {
		t.Fatalf("devices %v", got)
	}
	got := columns(rep, "results", "meets", "doesNotMeet", "cannotTell", "stale")
	if !slices.EqualFunc(got[0], []any{4, 1, 1, 1, 1}, func(x, y any) bool { return x == y }) {
		t.Errorf("alpha %v", got[0])
	}
	if !slices.EqualFunc(got[1], []any{1, 1, 0, 0, 0}, func(x, y any) bool { return x == y }) {
		t.Errorf("bravo %v", got[1])
	}

	// A selected pack that reaches none of the results empties the report, as it empties the site card.
	pack := f.id(`INSERT INTO compliance_packs (key, version, kind, title, origin, licence_class, manifest_sha256)
		VALUES ('test-pack', '1', 'library', 'Test', 'builtin', 'ORIGINAL', 'x') RETURNING id`)
	f.exec(`INSERT INTO compliance_org_packs (organization_id, pack_id) VALUES ($1, $2)`, f.acme, pack)
	if rep, err = f.svc.Run(f.ctx, admin, "compliance", Query{}, PreviewRows); err != nil || len(rep.Rows) != 0 {
		t.Fatalf("outside the selected packs: %d rows, %v", len(rep.Rows), err)
	}
}

func TestDisksReportListsEachDisk(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	d := f.device(f.acme, f.hq, "alpha", "linux", time.Minute)
	f.disk(d, "a", "sda", "healthy", false)
	f.disk(d, "b", "nvme0n1", "warning", false)
	f.disk(d, "c", "sdb", "failing", true)
	rep, err := f.svc.Run(f.ctx, admin, "disks", Query{}, PreviewRows)
	if err != nil {
		t.Fatal(err)
	}
	if got := column(rep, "disk"); !slices.Equal(got, []any{"nvme0n1", "sda"}) {
		t.Fatalf("disks %v (a disk its agent no longer lists is left out)", got)
	}
	if got := columns(rep, "health", "temperature", "selfTest", "wear"); got[0][0] != "warning" || got[0][1] != 41.0 || got[0][2] != "Passed" || got[0][3] != 7.0 {
		t.Errorf("row %v", got[0])
	}
}

// complianceResult stores one result of a control on a device, in a scan of the organization (enabling the module).
func (f *fixture) complianceResult(org, dev uuid.UUID, control, state, age string) {
	f.t.Helper()
	f.exec(`INSERT INTO compliance_org_settings (organization_id, enabled, freshness_days) VALUES ($1, true, 30) ON CONFLICT DO NOTHING`, org)
	scan := f.id(`INSERT INTO compliance_scans (organization_id, trigger, selection, state) VALUES ($1, 'manual', '{}', 'done') RETURNING id`, org)
	f.exec(`INSERT INTO compliance_results_history (organization_id, scan_id, device_id, control_id, control_version, state, checked_at)
		VALUES ($1, $2, $3, $4, 1, $5, now() - $6::interval)`, org, scan, dev, control, state, age)
}

// disk stores one disk of a device, with a temperature, a passed self-test and a wear fact.
func (f *fixture) disk(dev uuid.UUID, key, name, state string, missing bool) {
	f.t.Helper()
	since := "NULL"
	if missing {
		since = "now()"
	}
	f.exec(`INSERT INTO device_disk_health (device_id, disk_key, unstable, name, model, serial, state, reason, detail, read_at, received_at, protocol, route,
			facts, attributes, judged_level, judged_at, judged_reason, judged_detail, missing_since)
		VALUES ($1, repeat($2, 32), false, $3, 'M', 'S', $4, '', 'detail', now(), now(), '', '',
		'[{"name":"temperature","value":41},{"name":"selfTest","value":0},{"name":"wear","value":7}]', '[]', $4, now(), '', '', `+since+`)`, dev, key, name, state)
}
