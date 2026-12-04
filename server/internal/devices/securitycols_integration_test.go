//go:build integration

package devices_test

import (
	"context"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/devices"
)

func TestListSecurityColumnsAndFilters(t *testing.T) {
	w := newWorld(t)
	ctx := context.Background()
	add := func(name string) uuid.UUID {
		return w.insert(t, `INSERT INTO devices (organization_id, site_id, name, platform, roles) VALUES ($1, $2, $3, 'windows',
			'[{"name":"windows_backup","state":"present"}]') RETURNING id`, w.acme, w.hq, name)
	}
	good, bad, none := add("good"), add("bad"), add("none")
	snap := func(dev uuid.UUID, action, data string) {
		w.exec(t, `INSERT INTO windows_module_snapshots (device_id, module, action, taken_at, data) VALUES ($1, $2, $3, now(), $4::jsonb)`,
			dev, map[string]string{"defender.status": "defender", "windows_backup.status": "windows_backup"}[action], action, data)
	}
	now := time.Now().UTC().Format(time.RFC3339)
	snap(good, "defender.status", `{"realTimeProtectionEnabled":true,"tamperProtected":true,"runningMode":"Normal","signatureAgeDays":1}`)
	snap(bad, "defender.status", `{"realTimeProtectionEnabled":false,"tamperProtected":true,"runningMode":"Normal","signatureAgeDays":1}`)
	snap(good, "windows_backup.status", `{"installed":true,"configured":true,"lastSuccess":"`+now+`"}`)
	snap(bad, "windows_backup.status", `{"installed":true,"configured":true}`)

	// Compliance: two results on "bad", one failing; the module is on.
	w.exec(t, `INSERT INTO compliance_org_settings (organization_id, enabled) VALUES ($1, true)`, w.acme)
	scan := w.insert(t, `INSERT INTO compliance_scans (organization_id, trigger, selection, state) VALUES ($1, 'manual', '{}', 'done') RETURNING id`, w.acme)
	for _, r := range [][2]string{{"c.one", "in_place"}, {"c.two", "not_in_place"}} {
		w.exec(t, `INSERT INTO compliance_results_history (organization_id, scan_id, device_id, control_id, control_version, state, checked_at)
			VALUES ($1, $2, $3, $4, 1, $5, now())`, w.acme, scan, bad, r[0], r[1])
	}

	list := func(q devices.Query) map[string]*devices.Device {
		t.Helper()
		got, err := w.svc.List(ctx, w.sys, q)
		if err != nil {
			t.Fatal(err)
		}
		m := map[string]*devices.Device{}
		for _, d := range got {
			m[d.Name] = d
		}
		return m
	}
	all := list(devices.Query{})
	if d := all["good"]; d.Defender == nil || *d.Defender != devices.DefenderProtected || d.Backup == nil || *d.Backup != devices.BackupOK || d.Compliance != nil {
		t.Fatalf("good = %+v", d)
	}
	if d := all["bad"]; d.Defender == nil || *d.Defender != devices.DefenderOff || d.Backup == nil || *d.Backup != devices.BackupOverdue ||
		d.Compliance == nil || d.Compliance.Failing != 1 || d.Compliance.Total != 2 {
		t.Fatalf("bad = %+v", d)
	}
	if d := all["none"]; d.Defender != nil || d.Backup != nil || d.Compliance != nil {
		t.Fatalf("none = %+v", d)
	}
	_ = none
	if got := list(devices.Query{Defender: devices.DefenderAttention}); len(got) != 1 || got["bad"] == nil {
		t.Fatalf("defender attention = %d", len(got))
	}
	if got := list(devices.Query{Backup: devices.BackupOK}); len(got) != 1 || got["good"] == nil {
		t.Fatalf("backup ok = %d", len(got))
	}
	if got := list(devices.Query{Backup: devices.BackupAttention}); len(got) != 1 || got["bad"] == nil {
		t.Fatalf("backup attention = %d", len(got))
	}
	if got := list(devices.Query{Compliance: devices.ComplianceFailing}); len(got) != 1 || got["bad"] == nil {
		t.Fatalf("compliance failing = %d", len(got))
	}
	if _, err := w.svc.List(ctx, w.sys, devices.Query{Defender: "nope"}); err == nil {
		t.Fatal("an unknown defender filter was accepted")
	}

	// A selected pack that reaches none of the results hides them, in the column and in the filter.
	pack := w.insert(t, `INSERT INTO compliance_packs (key, version, kind, title, origin, licence_class, manifest_sha256)
		VALUES ('test-pack', '1', 'library', 'Test', 'builtin', 'ORIGINAL', 'x') RETURNING id`)
	w.exec(t, `INSERT INTO compliance_org_packs (organization_id, pack_id) VALUES ($1, $2)`, w.acme, pack)
	if got := list(devices.Query{}); got["bad"].Compliance != nil {
		t.Fatalf("a result outside the selected packs still shows: %+v", got["bad"].Compliance)
	}
	if got := list(devices.Query{Compliance: devices.ComplianceFailing}); len(got) != 0 {
		t.Fatalf("compliance failing outside the selected packs = %d", len(got))
	}
}
