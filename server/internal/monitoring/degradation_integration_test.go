//go:build integration

package monitoring

import (
	"context"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Degradation alerts (ADR-0065, slice 6): the history says a thing got worse.
// Reports go in through the hardware service as the agent API stores them; the
// older samples are written under the reading, as the days before it.

// oldBattery puts a battery sample days ago.
func (f *diskFixture) oldBattery(dev uuid.UUID, days int, wear float64) {
	f.exec(`INSERT INTO device_hardware_item_samples (device_id, kind, item_key, at, state, metric)
		VALUES ($1, 'battery', 'BAT0', now() - make_interval(days => $2), 'healthy', $3)`, dev, days, wear)
}

// oldDisk puts a disk sample days ago, for every disk the device has.
func (f *diskFixture) oldDisk(dev uuid.UUID, days int, wear, errs int) {
	f.exec(`INSERT INTO device_disk_health_samples (device_id, disk_key, at, state, judged, wear, reallocated)
		SELECT device_id, disk_key, now() - make_interval(days => $2), 'healthy', true, $3, $4
		FROM device_disk_health WHERE device_id = $1`, dev, days, wear, errs)
}

func TestBatteryFallingAlerts(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindBatteryFalling)
	dev := f.device(f.acme, f.hq, "laptop-01", 0)

	// 12% worn now, 10% worn 20 days ago: a rise of 2 points, under the 5.
	f.oldBattery(dev, 20, 10)
	f.hardwareReport(dev, batteryReport(50160))
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("opened %+v", r)
	}
	// 18% worn now: a rise of 8 points in 20 days.
	f.exec(`DELETE FROM device_hardware_item_samples WHERE at > now() - interval '1 day'`)
	f.hardwareReport(dev, batteryReport(46740))
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("opened %+v", r)
	}
	a := f.diskAlert(dev, "Battery capacity falling", "BAT0")
	if a == nil || a.Kind != KindBatteryFalling || a.Value != 8 || a.Subject != "BAT0" || a.Severity != SeverityWarning ||
		a.Detail != "Capacity fell: wear rose 8 points in 30 days" {
		t.Fatalf("alert %+v", a)
	}
	if r := f.evaluate(); r.Opened != 0 || r.Resolved != 0 {
		t.Fatalf("again %+v", r)
	}
	// The battery's other alert kind is untouched: the wear itself is under 40%.
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'battery'`); n != 0 {
		t.Fatalf("%d wear alerts", n)
	}
	// The old sample leaves the window: nothing rises any more, the alert resolves.
	f.exec(`DELETE FROM device_hardware_item_samples`)
	f.oldBattery(dev, 2, 18)
	f.oldBattery(dev, 1, 18)
	if r := f.evaluate(); r.Resolved != 1 || f.diskAlert(dev, "Battery capacity falling", "BAT0") != nil {
		t.Fatalf("not resolved %+v", r)
	}
}

func TestBatteryFallingNeedsTwoSamples(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindBatteryFalling)
	dev := f.device(f.acme, f.hq, "laptop-01", 0)
	f.hardwareReport(dev, batteryReport(20000))
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("opened on one sample %+v", r)
	}
}

func TestDiskWearAndErrorsRising(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindDiskWearRising)
	f.enableKind(KindDiskErrorsRising)
	dev := f.device(f.acme, f.hq, "srv-01", 0)
	// ataDisk: wear 10, 6 reallocated sectors now.
	f.report(dev, ataDisk("sda", "A1", agentproto.SMARTPassed, 6, 0))
	f.oldDisk(dev, 3, 9, 4)
	f.oldDisk(dev, 10, 3, 0)

	// Wear 3 to 10 in 10 days (7 points, over 5); sectors 0 to 6 in 7 days
	// (the 10-day-old sample is outside the 7-day window: 4 to 6, 2 under 5).
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("opened %+v", r)
	}
	w := f.diskAlert(dev, "Disk wear rising fast", "sda · Example SSD 500GB")
	if w == nil || w.Kind != KindDiskWearRising || w.Value != 7 || w.Detail != "Endurance used rose 7 points in 30 days" || len(w.Subject) != 32 {
		t.Fatalf("wear alert %+v", w)
	}
	if f.diskAlert(dev, "Disk errors rising", "sda · Example SSD 500GB") != nil {
		t.Fatal("errors alert opened on a rise of 2")
	}
	// More sectors: 4 to 12.
	f.exec(`DELETE FROM device_disk_health_samples WHERE at > now() - interval '1 minute'`)
	f.report(dev, ataDisk("sda", "A1", agentproto.SMARTPassed, 12, 0))
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("opened %+v", r)
	}
	e := f.diskAlert(dev, "Disk errors rising", "sda · Example SSD 500GB")
	if e == nil || e.Kind != KindDiskErrorsRising || e.Value != 8 || e.Severity != SeverityWarning ||
		e.Detail != "8 more reallocated sectors and media errors in 7 days" {
		t.Fatalf("errors alert %+v", e)
	}
	// A disk that is gone changes nothing for others and opens nothing new.
	f.exec(`UPDATE device_disk_health SET missing_since = now() WHERE device_id = $1`, dev)
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("opened for a missing disk %+v", r)
	}
}

func TestDegradationPolicyValidation(t *testing.T) {
	for _, tc := range []struct {
		kind string
		n    int
		ok   bool
	}{
		{KindBatteryFalling, 5, true}, {KindBatteryFalling, 0, false}, {KindBatteryFalling, 101, false},
		{KindDiskWearRising, 100, true}, {KindDiskErrorsRising, 1000, true}, {KindDiskErrorsRising, 1001, false},
	} {
		cd := &condition{name: "x", kind: tc.kind, severity: SeverityWarning, threshold: &tc.n, minutes: 7, enabled: true}
		if err := cd.validate(); (err == nil) != tc.ok {
			t.Errorf("%s %d: %v", tc.kind, tc.n, err)
		}
		if tc.ok && cd.minutes != DiskMinutes {
			t.Errorf("%s: minutes %d", tc.kind, cd.minutes)
		}
	}
	cd := &condition{name: "x", kind: KindBatteryFalling, severity: SeverityWarning, minutes: 7}
	if cd.validate() == nil {
		t.Error("no threshold accepted")
	}
}

// The alert hook (the automation engine) hears of the three kinds: the
// evaluation returns what it opened.
func TestDegradationReachesTheHook(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindBatteryFalling)
	dev := f.device(f.acme, f.hq, "laptop-01", 0)
	f.oldBattery(dev, 20, 5)
	f.hardwareReport(dev, batteryReport(46740))
	var heard []OpenedAlert
	f.svc.OnOpened(func(_ context.Context, o []OpenedAlert) { heard = append(heard, o...) })
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("opened %+v", r)
	}
	if len(heard) != 1 || heard[0].Kind != KindBatteryFalling || heard[0].DeviceID != dev || heard[0].Name != "Battery capacity falling" {
		t.Fatalf("hook heard %+v", heard)
	}
}
