//go:build integration

package hardware_test

import (
	"os"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/redfish"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func redfishFile(t *testing.T, name string) []byte {
	t.Helper()
	b, err := os.ReadFile("../../../agent/hardware/testdata/redfish/" + name)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

// A Redfish reading, parsed from the DMTF mockup's files, is stored as items
// and events: the in-band items stay, a second reading replaces the Redfish
// items and adds only the log entries it has not seen, and a reading that
// failed changes nothing.
func TestRecordRedfish(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "srv-bmc")
	th, err := redfish.ParseThermal(redfishFile(t, "thermal.json"))
	if err != nil {
		t.Fatal(err)
	}
	pw, _ := redfish.ParsePower(redfishFile(t, "power.json"))
	ev, _, _ := redfish.ParseEntries(redfishFile(t, "sel_entries.json"))
	rep := &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactRead}, Sensors: th, Supplies: pw, Events: ev}

	// An in-band supply that must survive.
	f.sendReport(dev, agentproto.HardwareReport{Power: &agentproto.PowerReport{Section: agentproto.Section{State: agentproto.FactRead},
		Supplies: []agentproto.PowerSupply{{Name: "PSU 1", Source: agentproto.SourceSMBIOS, Status: agentproto.SupplyOK}}}})

	n, err := f.svc.RecordRedfish(f.ctx, dev, rep)
	if err != nil || n != 2 {
		t.Fatalf("%d new events, %v", n, err)
	}
	got := f.items(f.super, dev)
	if _, ok := got["psu/smbios:PSU 1"]; !ok {
		t.Error("the in-band supply was replaced")
	}
	if it := got["sensor/temperature:redfish/CPU1 Temp"]; it.State != "warning" && it.State != "healthy" && it.State != "failing" {
		t.Errorf("a Redfish temperature: %+v", it)
	}
	var supply bool
	for k, it := range got {
		if it.Kind == "psu" && strings.HasPrefix(k, "psu/redfish:") {
			supply = it.State == "warning" // the mockup's supply says Warning
		}
	}
	if !supply {
		t.Errorf("the Redfish supply: %v", got)
	}
	if c := f.count(`SELECT count(*) FROM device_hardware_events WHERE device_id = $1 AND severity = 'critical'`, dev); c != 2 {
		t.Errorf("%d events", c)
	}

	// Again, with one more entry: only that one is new.
	rep.Events = append(rep.Events, agentproto.RedfishEvent{ID: "3", Severity: "Warning", Created: time.Date(2026, 12, 4, 0, 0, 0, 0, time.UTC), Message: "Fan slow"})
	if n, err := f.svc.RecordRedfish(f.ctx, dev, rep); err != nil || n != 1 {
		t.Fatalf("second reading: %d new, %v", n, err)
	}
	// A failed reading changes nothing.
	failed := &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonTimeout}}
	if n, err := f.svc.RecordRedfish(f.ctx, dev, failed); err != nil || n != 0 {
		t.Fatalf("failed reading: %d %v", n, err)
	}
	if c := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND (item_key LIKE '%redfish%')`, dev); c == 0 {
		t.Error("a failed reading removed the items")
	}
}

// Storage, memory and battery parts of a reading become items of their own
// kinds, judged by the controller's word (no word is unknown, never healthy; a
// drive that predicts its failure is failing), and the next reading replaces
// them.
func TestRecordRedfishParts(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.acme, f.hq, "srv-parts")
	life := 5
	rep := &agentproto.RedfishReport{Section: agentproto.Section{State: agentproto.FactRead}, Parts: []agentproto.RedfishPart{
		{Kind: agentproto.PartController, ID: "1/0", Name: "RAID", Health: "OK"},
		{Kind: agentproto.PartVolume, ID: "1", Name: "Virtual Disk 1", Health: "Warning", Detail: "RAID1"},
		{Kind: agentproto.PartDrive, ID: "d1", Name: "Drive 1", Health: "OK", FailurePredicted: true},
		{Kind: agentproto.PartDrive, ID: "d2", Name: "Drive 2", Health: "OK", LifeLeftPercent: &life},
		{Kind: agentproto.PartMemory, ID: "DIMM1", Name: "DIMM 1", Health: "Critical"},
		{Kind: agentproto.PartBattery, ID: "B1", Name: "Battery 1"},
		{Kind: "other", ID: "x", Name: "x", Health: "OK"},
	}}
	if _, err := f.svc.RecordRedfish(f.ctx, dev, rep); err != nil {
		t.Fatal(err)
	}
	want := map[string]string{"bmc_controller": "healthy", "bmc_volume": "warning", "bmc_memory": "failing", "bmc_battery": "unknown"}
	for kind, state := range want {
		if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND kind = $2 AND state = $3 AND item_key LIKE 'redfish:%'`, dev, kind, state); n != 1 {
			t.Errorf("%s in state %s: %d items", kind, state, n)
		}
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND kind = 'bmc_drive' AND (
		(item_key = 'redfish:d1' AND state = 'failing') OR (item_key = 'redfish:d2' AND state = 'warning'))`, dev); n != 2 {
		t.Errorf("%d drives judged as expected, want 2", n)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND kind LIKE 'bmc\_%'`, dev); n != 6 {
		t.Errorf("%d bmc items, want 6", n)
	}
	// The next reading replaces them.
	rep.Parts = rep.Parts[:1]
	if _, err := f.svc.RecordRedfish(f.ctx, dev, rep); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND kind LIKE 'bmc\_%'`, dev); n != 1 {
		t.Errorf("%d bmc items after the second reading, want 1", n)
	}
}
