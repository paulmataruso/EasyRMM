package hardware

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func byKey(items []Item, kind, key string) *Item {
	for i := range items {
		if items[i].Kind == kind && items[i].Key == key {
			return &items[i]
		}
	}
	return nil
}

func battery(design, full int64) agentproto.Battery {
	return agentproto.Battery{Name: "BAT0", Unit: agentproto.UnitMWh, DesignCapacity: read(design), FullCapacity: read(full),
		Cycles: read(300), ChargePercent: read(80), Status: agentproto.BatteryDischarging}
}

func TestJudgeBatteryByWear(t *testing.T) {
	cases := []struct {
		full  int64
		state string
		wear  float64
	}{
		{57000, StateHealthy, 0}, {50000, StateHealthy, 12}, {34200, StateWarning, 40}, {30000, StateWarning, 47},
		{22800, StateFailing, 60}, {5000, StateFailing, 91}, {60000, StateHealthy, 0},
	}
	for _, c := range cases {
		it := judgeBattery(battery(57000, c.full))
		if it.State != c.state || it.Metric == nil || *it.Metric != c.wear {
			t.Errorf("full %d: %s, metric %v; want %s, %v", c.full, it.State, it.Metric, c.state, c.wear)
		}
	}
	if it := judgeBattery(battery(57000, 30000)); !strings.Contains(it.Detail, "53%") || it.Facts["wear"] != 47 {
		t.Errorf("%+v", it)
	}
}

func TestJudgeBatteryUnreadCapacityIsUnknownNeverHealthy(t *testing.T) {
	b := battery(57000, 0)
	b.FullCapacity = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	it := judgeBattery(b)
	if it.State != StateUnknown || it.Metric != nil || it.Reason != agentproto.ReasonNotValid {
		t.Errorf("%+v", it)
	}
	// A design capacity of 0 is not a capacity to divide by.
	if it := judgeBattery(battery(0, 100)); it.State != StateUnknown || it.Metric != nil {
		t.Errorf("zero design: %+v", it)
	}
	// Garbage in a fact is invalid, not a number.
	b = battery(57000, 40000)
	huge := int64(1) << 50
	b.FullCapacity = agentproto.Fact{State: agentproto.FactRead, Value: &huge}
	if it := judgeBattery(b); it.State != StateUnknown {
		t.Errorf("huge: %+v", it)
	}
}

func TestJudgeItemsSectionsKeepTheirStates(t *testing.T) {
	// A virtual machine: every section is unsupported with its reason, and
	// has no items. Nothing is healthy.
	vm := agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonVirtualMachine}
	rep := &agentproto.HardwareReport{
		Batteries: &agentproto.BatteryReport{Section: vm},
		Errors:    &agentproto.ErrorReport{Memory: vm, WHEA: &agentproto.WHEAReport{Section: vm}},
		Sensors:   &agentproto.SensorReport{Section: vm},
	}
	items, kinds := judgeItems(rep)
	if len(items) != 4 || len(kinds) != 4 {
		t.Fatalf("%+v", items)
	}
	for _, it := range items {
		if it.State != StateUnsupported || it.Reason != agentproto.ReasonVirtualMachine || it.Key != "" || it.Metric != nil {
			t.Errorf("%s: %+v", it.Kind, it)
		}
	}
	// A section with an unknown reason or state is unknown (invalid_report).
	rep = &agentproto.HardwareReport{
		Batteries: &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: "bogus"}},
		Sensors:   &agentproto.SensorReport{Section: agentproto.Section{State: "healthy"}},
	}
	items, _ = judgeItems(rep)
	for _, it := range items {
		if it.State != StateUnknown || it.Reason != agentproto.ReasonInvalidReport {
			t.Errorf("%s: %+v", it.Kind, it)
		}
	}
	// A report with none of the sections touches none of the kinds.
	if items, kinds := judgeItems(&agentproto.HardwareReport{}); len(items) != 0 || len(kinds) != 0 {
		t.Errorf("%+v %v", items, kinds)
	}
}

func TestJudgeMemoryErrors(t *testing.T) {
	rep := &agentproto.HardwareReport{Errors: &agentproto.ErrorReport{
		Memory: agentproto.Section{State: agentproto.FactRead},
		Counters: []agentproto.ErrorCounter{
			{Source: "mc0", Corrected: read(150), Uncorrected: read(0)},
			{Source: "mc0/dimm0", Label: "DIMM_A1", Corrected: read(150), Uncorrected: read(0)},
			{Source: "mc1", Corrected: read(2), Uncorrected: read(3)},
			{Source: "mc2", Corrected: read(0), Uncorrected: read(0)},
			{Source: "mc3", Corrected: agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid), Uncorrected: read(0)},
		},
	}}
	items, _ := judgeItems(rep)
	if it := byKey(items, KindMemoryErrors, "mc0"); it.State != StateWarning || *it.Metric != 0 {
		t.Errorf("mc0 %+v", it)
	}
	// A DIMM's counts are part of its controller's: only the controller's
	// row carries the alert metric.
	if it := byKey(items, KindMemoryErrors, "mc0/dimm0"); it.State != StateWarning || it.Metric != nil || it.Label != "DIMM_A1" {
		t.Errorf("dimm %+v", it)
	}
	if it := byKey(items, KindMemoryErrors, "mc1"); it.State != StateFailing || *it.Metric != 3 {
		t.Errorf("mc1 %+v", it)
	}
	if it := byKey(items, KindMemoryErrors, "mc2"); it.State != StateHealthy {
		t.Errorf("mc2 %+v", it)
	}
	if it := byKey(items, KindMemoryErrors, "mc3"); it.State != StateUnknown {
		t.Errorf("a counter that could not be read must not be healthy: %+v", it)
	}
	if it := byKey(items, KindMemoryErrors, ""); it.State != StateReported {
		t.Errorf("section %+v", it)
	}
}

func TestJudgeWHEA(t *testing.T) {
	at := time.Now().Add(-time.Hour)
	mk := func(ce, ue int64) *Item {
		items, _ := judgeItems(&agentproto.HardwareReport{Errors: &agentproto.ErrorReport{
			Memory: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNotExposed},
			WHEA: &agentproto.WHEAReport{Section: agentproto.Section{State: agentproto.FactRead}, WindowHours: 168,
				Corrected: read(ce), Uncorrected: read(ue), LatestAt: &at, LatestID: 19},
		}})
		return byKey(items, KindWHEA, "")
	}
	if it := mk(0, 0); it.State != StateHealthy || *it.Metric != 0 {
		t.Errorf("%+v", it)
	}
	if it := mk(10, 0); it.State != StateWarning || !strings.Contains(it.Detail, "10 corrected") {
		t.Errorf("%+v", it)
	}
	if it := mk(3, 1); it.State != StateFailing || *it.Metric != 1 || it.Facts["latestId"] != 19 {
		t.Errorf("%+v", it)
	}
	// Windows has no EDAC: the memory counters say so and are not healthy.
	items, _ := judgeItems(&agentproto.HardwareReport{Errors: &agentproto.ErrorReport{
		Memory: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNotExposed}}})
	if it := byKey(items, KindMemoryErrors, ""); it.State != StateUnavailable || it.Reason != agentproto.ReasonNotExposed {
		t.Errorf("%+v", it)
	}
	// A WHEA query that failed is unknown, not zero events.
	items, _ = judgeItems(&agentproto.HardwareReport{Errors: &agentproto.ErrorReport{
		Memory: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNotExposed},
		WHEA:   &agentproto.WHEAReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonIOError}}}})
	if it := byKey(items, KindWHEA, ""); it.State != StateUnknown || it.Metric != nil {
		t.Errorf("%+v", it)
	}
}

func TestJudgeSensors(t *testing.T) {
	temp := func(v, high, crit int64) agentproto.Sensor {
		s := agentproto.Sensor{Kind: agentproto.SensorTemperature, Chip: "coretemp", Name: "Package id 0", Value: read(v)}
		if high > 0 {
			s.High = read(high)
		}
		if crit > 0 {
			s.Critical = read(crit)
		}
		return s
	}
	cases := []struct {
		s     agentproto.Sensor
		state string
	}{
		{temp(54, 100, 105), StateHealthy}, {temp(100, 100, 105), StateWarning}, {temp(105, 100, 105), StateFailing},
		{temp(54, 0, 0), StateReported}, {temp(200, 100, 105), StateUnknown},
		{agentproto.Sensor{Kind: agentproto.SensorFan, Name: "fan1", Value: read(0), Fault: true}, StateFailing},
		{agentproto.Sensor{Kind: agentproto.SensorFan, Name: "fan1", Value: read(1200)}, StateReported},
		{agentproto.Sensor{Kind: agentproto.SensorTemperature, Name: "t", Value: read(40), Fault: true}, StateUnknown},
		{agentproto.Sensor{Kind: agentproto.SensorThrottle, Name: "Core throttle events", Value: read(7)}, StateReported},
		{agentproto.Sensor{Kind: agentproto.SensorTemperature, Name: "t", Value: agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)}, StateUnknown},
	}
	for i, c := range cases {
		if it := judgeSensor(c.s); it.State != c.state {
			t.Errorf("case %d: %s, want %s (%+v)", i, it.State, c.state, it)
		}
	}
	// Sensors with the same chip and name keep unique keys.
	items, _ := judgeItems(&agentproto.HardwareReport{Sensors: &agentproto.SensorReport{
		Section: agentproto.Section{State: agentproto.FactRead},
		Sensors: []agentproto.Sensor{temp(50, 0, 0), temp(51, 0, 0)}}})
	if byKey(items, KindSensor, "temperature:coretemp/Package id 0") == nil || byKey(items, KindSensor, "temperature:coretemp/Package id 0#2") == nil {
		t.Errorf("%+v", items)
	}
}

func TestJudgeArrays(t *testing.T) {
	cases := []struct {
		a     agentproto.RAIDArray
		state string
	}{
		{agentproto.RAIDArray{Name: "md0", Devices: 2, Active: true, Action: "idle", Progress: -1}, StateHealthy},
		{agentproto.RAIDArray{Name: "md0", Devices: 2, Active: true, Action: "check", Progress: 40}, StateHealthy},
		{agentproto.RAIDArray{Name: "md0", Devices: 3, Degraded: 1, Active: true, Action: "recover"}, StateFailing},
		{agentproto.RAIDArray{Name: "md0", Devices: 2, Active: true, Action: "recover"}, StateWarning},
		{agentproto.RAIDArray{Name: "md0", Devices: 2, Active: false}, StateFailing},
	}
	for i, c := range cases {
		if it := judgeArray(c.a); it.State != c.state {
			t.Errorf("case %d: %s, want %s", i, it.State, c.state)
		}
	}
}

func TestJudgeMemoryModulesAreReportedNotJudged(t *testing.T) {
	items, kinds := judgeItems(&agentproto.HardwareReport{
		Memory: &agentproto.MemoryInfo{Section: agentproto.Section{State: agentproto.FactRead}, ECC: "single-bit ECC", Slots: 4, EmptySlots: 2,
			Modules: []agentproto.MemoryModule{{Slot: "DIMM_A1", SizeMB: 16384, SpeedMTs: 3200, Type: "DDR4"}, {Slot: "DIMM_A1", SizeMB: 8192}}},
		Board: &agentproto.BoardInfo{Section: agentproto.Section{State: agentproto.FactRead}, Manufacturer: "ASUSTeK", Product: "PRIME"},
	})
	if len(kinds) != 3 {
		t.Fatalf("%v", kinds)
	}
	m := byKey(items, KindMemoryModule, "DIMM_A1")
	if m == nil || m.State != StateReported || m.Facts["sizeMb"] != int64(16384) || byKey(items, KindMemoryModule, "DIMM_A1#2") == nil {
		t.Errorf("%+v", items)
	}
	if s := byKey(items, KindMemory, ""); s.Facts["ecc"] != "single-bit ECC" || s.Facts["slots"] != 4 {
		t.Errorf("%+v", s)
	}
	// A memory section that was not read has no modules.
	items, _ = judgeItems(&agentproto.HardwareReport{Memory: &agentproto.MemoryInfo{
		Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoSMBIOS},
		Modules: []agentproto.MemoryModule{{Slot: "x"}}}})
	if len(items) != 1 || items[0].State != StateUnavailable {
		t.Errorf("%+v", items)
	}
}

func TestJudgeItemsBoundsTheLists(t *testing.T) {
	rep := &agentproto.HardwareReport{Sensors: &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead}}}
	for i := 0; i < 500; i++ {
		rep.Sensors.Sensors = append(rep.Sensors.Sensors, agentproto.Sensor{Kind: agentproto.SensorFan, Name: strings.Repeat("x", 1000), Value: read(1)})
	}
	items, _ := judgeItems(rep)
	if len(items) != agentproto.MaxSensors+1 {
		t.Errorf("%d items", len(items))
	}
	for _, it := range items {
		if len(it.Label) > 4*maxItemText || len(it.Key) > 4*maxItemText {
			t.Fatalf("long text %d", len(it.Key))
		}
	}
}
