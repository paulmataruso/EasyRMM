//go:build integration

package jobs

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A second scan is refused as scan_running while one is queued or running,
// and a cancel is not.
func TestWinmodDefenderScanRunningRefusal(t *testing.T) {
	f := winmodFixture(t)
	admin := f.user("o@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	dev := f.winmodDevice("HQ-WIN", "windows")
	other := f.winmodDevice("HQ-WIN2", "windows")
	scan := func(d, action string) error {
		id := dev
		if d != "HQ-WIN" {
			id = other
		}
		_, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: id, Action: action})
		return err
	}
	if err := scan("HQ-WIN", "defender.scan_quick"); err != nil {
		t.Fatal(err)
	}
	for _, a := range []string{"defender.scan_quick", "defender.scan_full"} {
		if e, ok := apperr.As(scan("HQ-WIN", a)); !ok || e.Code != "scan_running" || e.Kind != apperr.KindConflict {
			t.Errorf("%s beside a scan: %v", a, e)
		}
	}
	if err := scan("HQ-WIN", "defender.scan_cancel"); err != nil {
		t.Errorf("cancel beside a scan: %v", err)
	}
	if err := scan("HQ-WIN2", "defender.scan_full"); err != nil {
		t.Errorf("another computer: %v", err)
	}
}

// A change to a setting the last read (at most five minutes old) says is owned
// is refused with 409 managed_by_policy before any job exists.
func TestWinmodDefenderManagedByPolicyFromSnapshot(t *testing.T) {
	f := winmodFixture(t)
	admin := f.user("o@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	dev := f.winmodDevice("HQ-WIN", "windows")
	keep := func(taken time.Time) {
		f.exec(`DELETE FROM windows_module_snapshots`)
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'defender', 'defender.preferences_read', '', $2, false, $3)`, dev, taken,
			`{"tamperProtected":false,"fields":[{"name":"MAPSReporting","group":"cloud","value":2,"supported":true,"managedBy":"group_policy"},`+
				`{"name":"ScanScheduleDay","group":"schedule","value":0,"supported":true,"managedBy":null}]}`)
	}
	set := func(field, value string) error {
		p, _ := json.Marshal(map[string]string{"field": field, "value": value})
		_, err := f.svc.RunWinmod(f.ctx, admin, WinmodInput{DeviceID: dev, Action: "defender.preferences_set", Params: p})
		return err
	}
	before := f.count(`SELECT count(*) FROM jobs`)

	keep(time.Now())
	if e, ok := apperr.As(set("MAPSReporting", "2")); !ok || e.Code != "managed_by_policy" || e.Kind != apperr.KindConflict {
		t.Fatalf("an owned setting: %v", e)
	}
	if got := f.count(`SELECT count(*) FROM jobs`) - before; got != 0 {
		t.Errorf("a refused change made %d jobs", got)
	}
	if err := set("ScanScheduleDay", "3"); err != nil {
		t.Errorf("a setting nobody owns: %v", err)
	}
	// An old read does not refuse: the script on the computer decides.
	keep(time.Now().Add(-time.Hour))
	if err := set("MAPSReporting", "2"); err != nil {
		t.Errorf("a stale read refused a change: %v", err)
	}
}
