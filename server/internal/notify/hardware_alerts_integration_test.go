//go:build integration

package notify

import "testing"

// The battery and hardware error alert kinds go through notification rules
// like every other kind: a rule that names them hears of them, with their
// subject and detail, and one that names other conditions does not.
func TestBatteryAndHardwareErrorAlertsAreNotified(t *testing.T) {
	f := newFx(t)
	want := newReceiver(t)
	other := newReceiver(t)
	f.rule(nil, "hardware", []Channel{f.platformHook(want, "hardware")}, func(r *Rule) {
		r.Conditions = ValueFilter{Mode: ModeList, Values: []string{"battery", "hardware_errors"}}
	})
	f.rule(nil, "disks only", []Channel{f.platformHook(other, "disks")}, func(r *Rule) {
		r.Conditions = ValueFilter{Mode: ModeList, Values: []string{"disk_health"}}
	})
	site := f.site(f.orgA, "Main office", "UTC")
	dev := f.device(f.orgA, site, "LAPTOP01")

	battery := f.id(`INSERT INTO alerts (device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
		VALUES ($1, 'Battery worn out', 'battery', 40, 15, 'warning', 'BAT0', 'BAT0', '47% of its design capacity lost; holds 53%', 47, 47, $2) RETURNING id`, dev, f.now())
	errs := f.id(`INSERT INTO alerts (device_id, name, kind, threshold, minutes, severity, detail, value, last_value, opened_at)
		VALUES ($1, 'Hardware errors', 'hardware_errors', 1, 15, 'critical', '3 uncorrected hardware errors', 3, 3, $2) RETURNING id`, dev, f.now())
	f.planAndSend()

	got := map[string]AlertItem{}
	for _, q := range want.got() {
		for _, a := range decode(t, q.body).Alerts {
			got[a.Kind] = a
		}
	}
	if a := got["battery"]; a.AlertID != battery || a.Subject != "BAT0" || a.Detail != "47% of its design capacity lost; holds 53%" || a.Device != "LAPTOP01" {
		t.Fatalf("battery: %+v", got)
	}
	if a := got["hardware_errors"]; a.AlertID != errs || a.Severity != "critical" || a.Detail != "3 uncorrected hardware errors" {
		t.Fatalf("hardware errors: %+v", got)
	}
	if len(other.got()) != 0 {
		t.Fatalf("the disk rule heard %v", f.events(other))
	}

	f.resolveAlert(battery, "cleared")
	f.planAndSend()
	if evs := f.events(want); evs[len(evs)-1] != EventAlertResolved {
		t.Fatalf("events: %v", evs)
	}
}
