package hardware

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func raidItem(items []Item, kind, key string) Item {
	for _, it := range items {
		if it.Kind == kind && it.Key == key {
			return it
		}
	}
	return Item{}
}

func TestJudgeHardwareRAID(t *testing.T) {
	rep := &agentproto.HardwareReport{HardwareRAID: &agentproto.HardwareRAIDReport{
		Section: agentproto.Section{State: agentproto.FactRead}, Tool: "storcli64",
		Controllers: []agentproto.RAIDController{{
			Index: 0, Model: "AVAGO MegaRAID SAS 9361-8i", Status: "Degraded", Battery: "Optimal", MemoryCorrectable: 3,
			Volumes: []agentproto.RAIDVolume{{ID: "0/0", Type: "RAID1", State: "Dgrd"}, {ID: "1/1", Type: "RAID5", State: "Optl"}, {ID: "2/2", State: "Pdgd"}},
			Drives: []agentproto.RAIDDrive{
				{Slot: "252:0", State: "Onln", MediaErrors: 0, PredictiveFailures: 2, SMARTAlert: true},
				{Slot: "252:1", State: "Offln", MediaErrors: 41},
				{Slot: "252:2", State: "Onln", MediaErrors: -1, OtherErrors: -1, PredictiveFailures: -1},
				{Slot: "252:3", State: "Rbld"},
				{Slot: "252:4", State: "Onln", MediaErrors: 5},
				{Slot: "252:5", State: "Weird"},
			},
		}},
	}}
	items, kinds := judgeItems(rep)
	if len(kinds) != 3 {
		t.Fatalf("kinds %v", kinds)
	}
	for _, c := range []struct {
		kind, key, state string
		metric           float64
	}{
		{KindRAIDController, "", StateReported, -1},
		{KindRAIDController, "c0", StateFailing, -1},
		{KindRAIDVolume, "c0:0/0", StateFailing, -1},
		{KindRAIDVolume, "c0:1/1", StateHealthy, -1},
		{KindRAIDVolume, "c0:2/2", StateWarning, -1},
		{KindRAIDDrive, "c0:252:0", StateWarning, -1},
		{KindRAIDDrive, "c0:252:1", StateFailing, -1},
		{KindRAIDDrive, "c0:252:2", StateHealthy, -1}, // counters not known: not a fault
		{KindRAIDDrive, "c0:252:3", StateWarning, -1},
		{KindRAIDDrive, "c0:252:4", StateWarning, -1},
		{KindRAIDDrive, "c0:252:5", StateWarning, -1},
	} {
		it := raidItem(items, c.kind, c.key)
		if it.State != c.state {
			t.Errorf("%s %q: %s, want %s (%q)", c.kind, c.key, it.State, c.state, it.Detail)
		}
		if c.metric >= 0 && (it.Metric == nil || *it.Metric != c.metric) {
			t.Errorf("%s %q: metric %v, want %v", c.kind, c.key, it.Metric, c.metric)
		}
	}
}

func TestJudgeControllerCacheAndBattery(t *testing.T) {
	if it := judgeRAIDController(agentproto.RAIDController{Status: "Optimal", Battery: "Optimal"}); it.State != StateHealthy {
		t.Errorf("%+v", it)
	}
	if it := judgeRAIDController(agentproto.RAIDController{Status: "Optimal", Battery: "Failed"}); it.State != StateWarning {
		t.Errorf("a failed battery: %+v", it)
	}
	if it := judgeRAIDController(agentproto.RAIDController{Status: "Optimal", Battery: "Learning"}); it.State != StateHealthy {
		t.Errorf("a learning cycle is normal: %+v", it)
	}
	if it := judgeRAIDController(agentproto.RAIDController{Status: "Optimal", MemoryUncorrectable: 1}); it.State != StateFailing {
		t.Errorf("uncorrectable cache errors: %+v", it)
	}
	if it := judgeRAIDController(agentproto.RAIDController{Status: "Mystery"}); it.State != StateWarning {
		t.Errorf("an unknown status is never healthy: %+v", it)
	}
}

func TestJudgeHardwareRAIDNotRead(t *testing.T) {
	items, kinds := judgeItems(&agentproto.HardwareReport{HardwareRAID: &agentproto.HardwareRAIDReport{
		Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoRAIDTool}}})
	if len(items) != 1 || len(kinds) != 3 || items[0].State != StateUnavailable || items[0].Reason != agentproto.ReasonNoRAIDTool {
		t.Errorf("%+v %v", items, kinds)
	}
}

func TestJudgeMemTest(t *testing.T) {
	at := time.Date(2026, 12, 1, 9, 0, 0, 0, time.UTC)
	items, kinds := judgeItems(&agentproto.HardwareReport{MemTest: &agentproto.MemTestReport{Errors: true, At: &at}})
	// The kind also holds volume scans, so a report never replaces the whole kind.
	if len(items) != 1 || len(kinds) != 0 || items[0].Key != "memtest" || items[0].State != StateFailing || items[0].Metric == nil || *items[0].Metric != 1 || items[0].Facts["at"] != "2026-12-01T09:00:00Z" {
		t.Errorf("%+v %v", items, kinds)
	}
	if it := judgeMemTest(&agentproto.MemTestReport{}); it.State != StateHealthy || *it.Metric != 0 {
		t.Errorf("%+v", it)
	}
}
