//go:build integration

package hardware_test

import (
	"encoding/json"
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/hardware"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// sendReport sends a whole hardware report.
func (f *fixture) sendReport(device uuid.UUID, rep agentproto.HardwareReport) {
	f.t.Helper()
	body, err := json.Marshal(rep)
	if err != nil {
		f.t.Fatal(err)
	}
	if err := f.svc.Record(f.ctx, device, body); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) items(c access.Caller, device uuid.UUID) map[string]hardware.ItemView {
	f.t.Helper()
	list, err := f.svc.Items(f.ctx, c, device)
	if err != nil {
		f.t.Fatal(err)
	}
	out := map[string]hardware.ItemView{}
	for _, it := range list {
		out[it.Kind+"/"+it.Key] = it
	}
	return out
}

func TestRecordItems(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "laptop-01")
	sec := agentproto.Section{State: agentproto.FactRead}
	vm := agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonVirtualMachine}

	// Nothing reported yet: an empty list, not a guess.
	if got := f.items(f.super, dev); len(got) != 0 {
		t.Fatalf("%v", got)
	}
	f.sendReport(dev, agentproto.HardwareReport{
		Memory: &agentproto.MemoryInfo{Section: sec, ECC: "none", Slots: 2, EmptySlots: 1,
			Modules: []agentproto.MemoryModule{{Slot: "DIMM1", SizeMB: 16384, SpeedMTs: 3200, Type: "DDR4"}}},
		Batteries: &agentproto.BatteryReport{Section: sec, Batteries: []agentproto.Battery{{
			Name: "BAT0", Unit: agentproto.UnitMWh, DesignCapacity: agentproto.Read(57000), FullCapacity: agentproto.Read(30000),
			Cycles: agentproto.Read(412), ChargePercent: agentproto.Read(90), Status: agentproto.BatteryCharging}}},
		Errors:  &agentproto.ErrorReport{Memory: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoEDAC}},
		Sensors: &agentproto.SensorReport{Section: vm},
		RAID: &agentproto.RAIDReport{Section: sec, Arrays: []agentproto.RAIDArray{
			{Name: "md0", Level: "raid1", Devices: 2, Degraded: 1, Active: true, Action: "idle", Progress: -1}}},
	})
	got := f.items(f.super, dev)
	for k, want := range map[string]struct{ state, reason string }{
		"memory/":             {hardware.StateReported, ""},
		"memory_module/DIMM1": {hardware.StateReported, ""},
		"battery/":            {hardware.StateReported, ""},
		"battery/BAT0":        {hardware.StateWarning, ""},
		"memory_errors/":      {hardware.StateUnavailable, agentproto.ReasonNoEDAC},
		"sensor/":             {hardware.StateUnsupported, agentproto.ReasonVirtualMachine},
		"raid/":               {hardware.StateReported, ""},
		"raid/md0":            {hardware.StateFailing, ""},
	} {
		it, ok := got[k]
		if !ok || it.State != want.state || it.Reason != want.reason {
			t.Errorf("%s = %+v, want %+v", k, it, want)
		}
	}
	if len(got) != 8 {
		t.Errorf("%d items: %v", len(got), got)
	}
	if b := got["battery/BAT0"]; b.Facts["wear"] != float64(47) || b.Detail == "" {
		t.Errorf("battery %+v", b)
	}

	// The next report replaces what it carries: the battery is gone, the
	// sensors now read. A disks-only report (an older agent) changes none.
	f.sendReport(dev, agentproto.HardwareReport{
		Batteries: &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNoBattery}},
		Sensors: &agentproto.SensorReport{Section: sec, Sensors: []agentproto.Sensor{
			{Kind: agentproto.SensorTemperature, Chip: "coretemp", Name: "Package id 0", Value: agentproto.Read(55), High: agentproto.Read(100)}}},
	})
	f.sendReport(dev, agentproto.HardwareReport{Disks: []agentproto.DiskHealth{nvme("nvme0n1", "N1", 0)}})
	got = f.items(f.super, dev)
	if _, ok := got["battery/BAT0"]; ok || got["battery/"].State != hardware.StateUnsupported || got["battery/"].Reason != agentproto.ReasonNoBattery {
		t.Errorf("battery %+v", got["battery/"])
	}
	if s := got["sensor/temperature:coretemp/Package id 0"]; s.State != hardware.StateHealthy || got["sensor/"].State != hardware.StateReported {
		t.Errorf("sensor %+v", s)
	}
	if got["memory/"].State != hardware.StateReported || got["raid/md0"].State != hardware.StateFailing {
		t.Errorf("kinds the report did not carry changed: %v", got)
	}

	// A viewer of another organization sees nothing of it.
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	theirs := f.device(f.other, f.plant, "theirs")
	if _, err := f.svc.Items(f.ctx, viewer, theirs); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's device: %v", err)
	}
	if got := f.items(viewer, dev); len(got) == 0 {
		t.Error("a viewer of the device's organization sees none")
	}
	// The rows go with the device.
	f.exec(`DELETE FROM devices WHERE id = $1`, dev)
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1`, dev); n != 0 {
		t.Errorf("%d rows left", n)
	}
}

// A hardware RAID report becomes controller, virtual drive and drive rows; a
// later report without the controller leaves none behind; a diagnostic row
// the job recorder wrote is not touched by a hardware report.
func TestRecordHardwareRAID(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "srv-raid")
	f.exec(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, received_at)
		VALUES ($1, 'diagnostic', 'memtest', 'Memory test', 'healthy', '', '', '{}', now())`, dev)
	f.sendReport(dev, agentproto.HardwareReport{HardwareRAID: &agentproto.HardwareRAIDReport{
		Section: agentproto.Section{State: agentproto.FactRead}, Tool: "storcli64",
		Controllers: []agentproto.RAIDController{{Index: 0, Model: "MegaRAID", Status: "Degraded",
			Volumes: []agentproto.RAIDVolume{{ID: "0/0", Type: "RAID1", State: "Dgrd"}},
			Drives:  []agentproto.RAIDDrive{{Slot: "252:1", State: "Offln"}}}}}})
	got := f.items(f.super, dev)
	for key, state := range map[string]string{
		"raid_controller/": "reported", "raid_controller/c0": "failing", "raid_volume/c0:0/0": "failing", "raid_drive/c0:252:1": "failing", "diagnostic/memtest": "healthy",
	} {
		if it, ok := got[key]; !ok || it.State != state {
			t.Errorf("%s: %+v", key, it)
		}
	}
	f.sendReport(dev, agentproto.HardwareReport{HardwareRAID: &agentproto.HardwareRAIDReport{
		Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoRAIDTool}}})
	got = f.items(f.super, dev)
	if _, ok := got["raid_drive/c0:252:1"]; ok || got["raid_controller/"].State != "unavailable" || got["diagnostic/memtest"].State != "healthy" {
		t.Errorf("after the tool went: %v", got)
	}
}

// The agent's memory test result replaces the memtest row and leaves a volume
// scan's row alone.
func TestRecordMemTest(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "pc-memtest")
	f.exec(`INSERT INTO device_hardware_items (device_id, kind, item_key, label, state, reason, detail, facts, received_at)
		VALUES ($1, 'diagnostic', 'chkdsk:C:', 'Volume scan C:', 'failing', '', '', '{}', now())`, dev)
	f.sendReport(dev, agentproto.HardwareReport{MemTest: &agentproto.MemTestReport{Errors: true}})
	got := f.items(f.super, dev)
	if got["diagnostic/memtest"].State != "failing" || got["diagnostic/chkdsk:C:"].State != "failing" {
		t.Fatalf("%v", got)
	}
	f.sendReport(dev, agentproto.HardwareReport{MemTest: &agentproto.MemTestReport{}})
	got = f.items(f.super, dev)
	if got["diagnostic/memtest"].State != "healthy" || got["diagnostic/chkdsk:C:"].State != "failing" {
		t.Errorf("%v", got)
	}
}
