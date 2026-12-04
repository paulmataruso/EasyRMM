//go:build integration

package monitoring

import (
	"context"
	"encoding/json"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Battery and hardware error alerts (ADR-0065, slices 3 and 4): reports go
// in through the hardware service, as the agent API stores them.

func (f *diskFixture) hardwareReport(device uuid.UUID, rep agentproto.HardwareReport) {
	f.t.Helper()
	body, err := json.Marshal(rep)
	if err != nil {
		f.t.Fatal(err)
	}
	if err := f.hw.Record(f.ctx, device, body); err != nil {
		f.t.Fatal(err)
	}
}

func batteryReport(full int64) agentproto.HardwareReport {
	return agentproto.HardwareReport{Batteries: &agentproto.BatteryReport{
		Section: agentproto.Section{State: agentproto.FactRead},
		Batteries: []agentproto.Battery{{Name: "BAT0", Model: "01AV430", Unit: agentproto.UnitMWh, DesignCapacity: read(57000),
			FullCapacity: read(full), Cycles: read(400), ChargePercent: read(80), Status: agentproto.BatteryDischarging}},
	}}
}

func errorsReport(ue int64) agentproto.HardwareReport {
	return agentproto.HardwareReport{Errors: &agentproto.ErrorReport{
		Memory:   agentproto.Section{State: agentproto.FactRead},
		Counters: []agentproto.ErrorCounter{{Source: "mc0", Corrected: read(5), Uncorrected: read(ue)}},
	}}
}

func (f *diskFixture) enableKind(kind string) {
	f.exec(`UPDATE alert_policies SET enabled = true WHERE kind = $1`, kind)
}

func TestBatteryAlerts(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindBattery)
	dev := f.device(f.acme, f.hq, "laptop-01", 0)

	// 57,000 mWh by design, 41,040 now: 28% worn, under the 40% threshold.
	f.hardwareReport(dev, batteryReport(41040))
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("opened %+v", r)
	}
	// 30,000 mWh: 47% worn.
	f.hardwareReport(dev, batteryReport(30000))
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("opened %+v", r)
	}
	a := f.diskAlert(dev, "Battery worn out", "BAT0")
	if a == nil || a.Kind != KindBattery || a.Value != 47 || a.Subject != "BAT0" || a.Detail != "47% of its design capacity lost; holds 53%" ||
		a.Severity != SeverityWarning {
		t.Fatalf("alert %+v", a)
	}
	if r := f.evaluate(); r.Opened != 0 || r.Resolved != 0 {
		t.Fatalf("again %+v", r)
	}
	// A reading that cannot tell leaves the alert as it is.
	unknown := batteryReport(0)
	unknown.Batteries.Batteries[0].FullCapacity = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	f.hardwareReport(dev, unknown)
	if r := f.evaluate(); r.Resolved != 0 || f.diskAlert(dev, "Battery worn out", "BAT0") == nil {
		t.Fatalf("after an unreadable report %+v", r)
	}
	// 39% worn is under the threshold but inside the margin: still open.
	f.hardwareReport(dev, batteryReport(34770))
	if r := f.evaluate(); r.Resolved != 0 {
		t.Fatalf("resolved inside the margin %+v", r)
	}
	// 30% worn: clear.
	f.hardwareReport(dev, batteryReport(39900))
	if r := f.evaluate(); r.Resolved != 1 || f.diskAlert(dev, "Battery worn out", "BAT0") != nil {
		t.Fatalf("not resolved %+v", r)
	}

	// Worn again, then the battery is taken out: the report still has the
	// section, with no battery in it, so the alert resolves as gone.
	f.hardwareReport(dev, batteryReport(20000))
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("reopen %+v", r)
	}
	gone := agentproto.HardwareReport{Batteries: &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactRead}}}
	f.hardwareReport(dev, gone)
	if r := f.evaluate(); r.Resolved != 1 {
		t.Fatalf("gone %+v", r)
	}
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'battery' AND resolution = 'subject_gone'`); n != 1 {
		t.Fatalf("%d resolved as gone", n)
	}
}

func TestBatteryNothingOnMachinesWithoutOne(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindBattery)
	dev := f.device(f.acme, f.hq, "vm-01", 0)
	f.hardwareReport(dev, agentproto.HardwareReport{Batteries: &agentproto.BatteryReport{
		Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonVirtualMachine}}})
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("%+v", r)
	}
}

func TestHardwareErrorAlerts(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindHardwareErrors)
	dev := f.device(f.acme, f.hq, "srv-01", 0)

	// Corrected errors alone open nothing.
	f.hardwareReport(dev, errorsReport(0))
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("opened %+v", r)
	}
	f.hardwareReport(dev, errorsReport(2))
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("opened %+v", r)
	}
	a := f.diskAlert(dev, "Hardware errors", "")
	if a == nil || a.Kind != KindHardwareErrors || a.Value != 2 || a.Severity != SeverityCritical || a.Detail != "2 uncorrected hardware errors" {
		t.Fatalf("alert %+v", a)
	}
	// The count rises: the alert follows it.
	f.hardwareReport(dev, errorsReport(5))
	f.evaluate()
	if a := f.diskAlert(dev, "Hardware errors", ""); a == nil || a.LastValue != 5 {
		t.Fatalf("alert %+v", a)
	}
	// A reboot clears the kernel's counters: the alert resolves.
	f.hardwareReport(dev, errorsReport(0))
	if r := f.evaluate(); r.Resolved != 1 {
		t.Fatalf("resolved %+v", r)
	}

	// Windows: WHEA's uncorrected events, and no memory counters.
	win := f.device(f.acme, f.hq, "pc-01", 0)
	f.hardwareReport(win, agentproto.HardwareReport{Errors: &agentproto.ErrorReport{
		Memory: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNotExposed},
		WHEA: &agentproto.WHEAReport{Section: agentproto.Section{State: agentproto.FactRead}, WindowHours: 168,
			Corrected: read(0), Uncorrected: read(1)},
	}})
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("whea %+v", r)
	}
	// A WHEA query that failed changes nothing.
	f.hardwareReport(win, agentproto.HardwareReport{Errors: &agentproto.ErrorReport{
		Memory: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNotExposed},
		WHEA:   &agentproto.WHEAReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonIOError}},
	}})
	if r := f.evaluate(); r.Resolved != 0 || f.diskAlert(win, "Hardware errors", "") == nil {
		t.Fatalf("after an unreadable query %+v", r)
	}
}

func TestHardwareDefaultPolicies(t *testing.T) {
	f := newFixture(t)
	for kind, want := range map[string]struct {
		name      string
		threshold int
		enabled   bool
	}{
		KindHardwareErrors: {"Hardware errors", 1, true},
		KindBattery:        {"Battery worn out", 40, false},
	} {
		var name string
		var threshold int
		var enabled bool
		if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(f.ctx, `SELECT name, threshold, enabled FROM alert_policies WHERE kind = $1 AND organization_id IS NULL`, kind).
				Scan(&name, &threshold, &enabled)
		}); err != nil {
			t.Fatal(err)
		}
		if name != want.name || threshold != want.threshold || enabled != want.enabled {
			t.Errorf("%s: %s %d %v", kind, name, threshold, enabled)
		}
	}
	for name, c := range map[string]struct {
		in    PolicyInput
		field string
	}{
		"battery without a percentage": {PolicyInput{Name: "B", Kind: KindBattery, Minutes: 30, Severity: SeverityWarning}, "threshold"},
		"battery over 100":             {PolicyInput{Name: "B", Kind: KindBattery, Threshold: ref(101), Minutes: 30, Severity: SeverityWarning}, "threshold"},
		"errors without a count":       {PolicyInput{Name: "E", Kind: KindHardwareErrors, Minutes: 30, Severity: SeverityWarning}, "threshold"},
		"errors over 1000":             {PolicyInput{Name: "E", Kind: KindHardwareErrors, Threshold: ref(1001), Minutes: 30, Severity: SeverityWarning}, "threshold"},
	} {
		if _, err := f.svc.CreatePolicy(f.ctx, f.super, c.in); !invalid(err, c.field) {
			t.Errorf("%s: %v", name, err)
		}
	}
	p := f.policy(f.super, PolicyInput{Name: "Worn", Kind: KindBattery, Threshold: ref(50), Minutes: 900, Severity: SeverityCritical})
	if p.Minutes != DiskMinutes || p.CheckName != nil || *p.Threshold != 50 {
		t.Errorf("%+v", p)
	}
}

// The alerts of the two hardware kinds, like disk health, reach OnOpened,
// which feeds the automation engine's alert hook (app.followAlerts).
func TestHardwareAlertsReachTheOpenedHook(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindBattery)
	f.enableKind(KindHardwareErrors)
	var heard []OpenedAlert
	f.svc.OnOpened(func(_ context.Context, o []OpenedAlert) { heard = append(heard, o...) })
	dev := f.device(f.acme, f.hq, "laptop-02", 0)

	rep := batteryReport(20000)
	rep.Errors = errorsReport(3).Errors
	f.hardwareReport(dev, rep)
	if r := f.evaluate(); r.Opened != 2 {
		t.Fatalf("opened %+v", r)
	}
	kinds := map[string]OpenedAlert{}
	for _, o := range heard {
		kinds[o.Kind] = o
	}
	if len(heard) != 2 || kinds[KindBattery].DeviceID != dev || kinds[KindHardwareErrors].DeviceID != dev ||
		kinds[KindBattery].OrganizationID != f.acme || kinds[KindBattery].ID == uuid.Nil ||
		kinds[KindBattery].Name != "Battery worn out" || kinds[KindHardwareErrors].Severity != SeverityCritical {
		t.Fatalf("heard %+v", heard)
	}
	// Told once: a second evaluation opens nothing new.
	heard = nil
	f.evaluate()
	if len(heard) != 0 {
		t.Fatalf("heard again %+v", heard)
	}
}

// A memory test that found errors (a diagnostic item the server kept from the
// run's output) is a hardware error; one that found none resolves the alert.
func TestMemoryTestFailureIsAHardwareError(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindHardwareErrors)
	dev := f.device(f.acme, f.hq, "pc-02", 0)
	set := func(state string, metric float64) {
		f.exec(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, metric, received_at)
			VALUES ($1, 'diagnostic', 'memtest', 'Memory test', $2, '', '', '{}', $3, now())
			ON CONFLICT (device_id, kind, item_key) DO UPDATE SET state = EXCLUDED.state, metric = EXCLUDED.metric, received_at = now()`, dev, state, metric)
	}
	set("failing", 1)
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("failed test %+v", r)
	}
	set("healthy", 0)
	if r := f.evaluate(); r.Resolved != 1 {
		t.Fatalf("clean test %+v", r)
	}
}

// Failing power supplies, fans and temperatures that a management controller
// reports over Redfish are one alert a device; the same kinds read in-band do
// not count, and the alert resolves when none is failing.
func TestServerHardwareAlert(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindServerHardware)
	dev := f.device(f.acme, f.hq, "srv-04", 0)
	set := func(kind, key, state string) {
		f.exec(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, received_at)
			VALUES ($1, $2, $3, $3, $4, '', '', '{}', now())
			ON CONFLICT (device_id, kind, item_key) DO UPDATE SET state = EXCLUDED.state, received_at = now()`, dev, kind, key, state)
	}
	set("psu", "redfish:PSU 1", "healthy")
	set("sensor", "temperature:redfish/Inlet", "healthy")
	// An in-band supply and fan that fail are not the controller's.
	set("psu", "smbios:PSU 2", "failing")
	set("sensor", "fan:coretemp/Fan 1", "failing")
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("healthy at the controller %+v", r)
	}
	set("psu", "redfish:PSU 1", "failing")
	set("sensor", "temperature:redfish/Inlet", "failing")
	set("bmc_battery", "redfish:Module1", "failing")
	// A failing drive at the controller is a RAID alert's, not this one's.
	set("bmc_drive", "redfish:d1", "failing")
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("failing %+v", r)
	}
	if a := f.diskAlert(dev, "Server hardware failing", ""); a == nil || a.Value != 3 || a.Detail != "3 power supplies, fans, temperatures, memory modules, batteries or storage controllers at the management controller are failing" {
		t.Errorf("alert %+v", a)
	}
	set("psu", "redfish:PSU 1", "healthy")
	set("sensor", "temperature:redfish/Inlet", "healthy")
	set("bmc_battery", "redfish:Module1", "healthy")
	if r := f.evaluate(); r.Resolved != 1 {
		t.Fatalf("repaired %+v", r)
	}
}

// A failing volume or drive that a management controller reports is counted by
// the RAID alert.
func TestRedfishDrivesCountInTheRAIDAlert(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindRAIDDegraded)
	dev := f.device(f.acme, f.hq, "srv-05", 0)
	f.exec(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, received_at)
		VALUES ($1, 'bmc_drive', 'redfish:d1', 'Drive 1', 'failing', '', '', '{}', now())`, dev)
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("failing drive %+v", r)
	}
}

// Failing RAID arrays, virtual drives and drives are one alert a device; it
// resolves when none is failing.
func TestRAIDDegradedAlert(t *testing.T) {
	f := newDiskFixture(t)
	f.enableKind(KindRAIDDegraded)
	dev := f.device(f.acme, f.hq, "srv-03", 0)
	set := func(kind, key, state string) {
		f.exec(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, received_at)
			VALUES ($1, $2, $3, $3, $4, '', '', '{}', now())
			ON CONFLICT (device_id, kind, item_key) DO UPDATE SET state = EXCLUDED.state, received_at = now()`, dev, kind, key, state)
	}
	set("raid", "", "reported") // a section row is not counted
	set("raid_volume", "c0:0/0", "healthy")
	if r := f.evaluate(); r.Opened != 0 {
		t.Fatalf("healthy %+v", r)
	}
	set("raid_volume", "c0:0/0", "failing")
	set("raid_drive", "c0:252:1", "failing")
	if r := f.evaluate(); r.Opened != 1 {
		t.Fatalf("failing %+v", r)
	}
	set("raid_volume", "c0:0/0", "healthy")
	set("raid_drive", "c0:252:1", "healthy")
	if r := f.evaluate(); r.Resolved != 1 {
		t.Fatalf("repaired %+v", r)
	}
}
