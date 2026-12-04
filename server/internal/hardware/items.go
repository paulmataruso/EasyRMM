package hardware

import (
	"fmt"
	"math"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/inventory"
)

// The rest of the hardware report (ADR-0065 slices 2 to 5, and software
// RAID of slice 8): memory modules, the motherboard, batteries, hardware
// error counters, sensors and RAID arrays. The agent reports what it read;
// this file cleans it and judges it with one table of rules, as judge.go does
// for disks, so that a rule changes without an agent update.
//
// Each kind of hardware is a section row (item key "") that carries the
// section's own state, and one row per thing in it (a battery, a sensor, an
// array). A section that was not read, whole, has only its row, with its
// state and reason: unsupported, unavailable or unknown. Nothing here makes a
// section healthy that was not read.

// Kinds of item.
const (
	KindMemory       = "memory"
	KindMemoryModule = "memory_module"
	KindBoard        = "board"
	KindBattery      = "battery"
	KindMemoryErrors = "memory_errors"
	KindWHEA         = "whea"
	KindSensor       = "sensor"
	KindRAID         = "raid"
	KindPSU          = "psu"
	KindController   = "controller"
	// The parts a management controller reports over Redfish (ADR-0098), with
	// keys that start "redfish:": its storage controllers, volumes and drives,
	// memory modules and batteries. They are kept apart from the in-band kinds,
	// whose cards expect their own facts; the alerts count them.
	KindBMCController = "bmc_controller"
	KindBMCVolume     = "bmc_volume"
	KindBMCDrive      = "bmc_drive"
	KindBMCMemory     = "bmc_memory"
	KindBMCBattery    = "bmc_battery"
	// KindDiagnostic holds the outcome of a Windows diagnostic: the memory test
	// (key "memtest"), read from the System log by the agent, and a volume scan
	// ("chkdsk:C:"), read from a run's output (diskselftest/diag.go).
	KindDiagnostic = "diagnostic"
)

// Rules of the table, in numbers. Decided in review (nothing here was
// decided by the owner).
const (
	// BatteryWearWarning and BatteryWearFailing are the wear, in percent
	// of the design capacity lost, at which a battery is a warning and
	// failing. Typical laptops lose 20% in their first years; at 40% the
	// battery gives well under the runtime it was bought for.
	BatteryWearWarning = 40
	BatteryWearFailing = 60
	// CorrectedWarning is the corrected memory errors since boot, and
	// WHEACorrectedWarning the corrected hardware error events in a week,
	// at which the hardware is a warning. Uncorrected ones are always
	// failing.
	CorrectedWarning     = 100
	WHEACorrectedWarning = 10
)

// Item is one row: a section's own state (Key "") or a thing in it.
type Item struct {
	Kind  string
	Key   string
	Label string
	State string
	// Reason is the code of a state that is not read; Detail is in words
	// what made the item warning or failing, or what the agent added.
	Reason string
	Detail string
	// Facts is what the console shows, by name.
	Facts map[string]any
	// Metric is the number the alert kinds watch: wear in percent for a
	// battery, uncorrected errors for error counters; nil when none.
	Metric *float64
}

// maxItemText bounds every text of an item.
const maxItemText = 120

func txt(s string) string { return inventory.Text(s, maxItemText) }

// numFact is a numeric fact as the console shows it.
func numFact(f agentproto.Fact, lo, hi int64) map[string]any {
	switch f.State {
	case agentproto.FactRead:
		if f.Value == nil || *f.Value < lo || *f.Value > hi {
			return map[string]any{"state": StateUnknown, "reason": agentproto.ReasonInvalidReport}
		}
		return map[string]any{"state": "read", "value": *f.Value}
	case agentproto.FactUnknown, agentproto.FactUnsupported, agentproto.FactUnavailable:
		reason := f.Reason
		if !agentproto.KnownReason(reason) {
			return map[string]any{"state": StateUnknown, "reason": agentproto.ReasonInvalidReport}
		}
		return map[string]any{"state": f.State, "reason": reason}
	}
	return map[string]any{"state": StateUnknown, "reason": agentproto.ReasonInvalidReport}
}

// factValue returns a fact's value when it was read, within bounds.
func factValue(f agentproto.Fact, lo, hi int64) (int64, bool) {
	if f.State != agentproto.FactRead || f.Value == nil || *f.Value < lo || *f.Value > hi {
		return 0, false
	}
	return *f.Value, true
}

// sectionItem makes a section's own row. A section that was read is
// reported (EasyRMM does not judge it itself; its items are judged); one
// that was not carries its state and reason, an unknown one for a state or a
// reason the server does not know.
func sectionItem(kind string, s agentproto.Section, facts map[string]any) Item {
	it := Item{Kind: kind, Label: "", Detail: txt(s.Detail), Facts: facts}
	switch s.State {
	case agentproto.FactRead:
		it.State = StateReported
	case agentproto.FactUnknown, agentproto.FactUnsupported, agentproto.FactUnavailable:
		it.State, it.Reason = s.State, s.Reason
		if !agentproto.KnownReason(s.Reason) {
			it.State, it.Reason = StateUnknown, agentproto.ReasonInvalidReport
		}
		it.Facts = map[string]any{}
	default:
		it.State, it.Reason = StateUnknown, agentproto.ReasonInvalidReport
		it.Facts = map[string]any{}
	}
	if it.Facts == nil {
		it.Facts = map[string]any{}
	}
	return it
}

// readSection reports whether a section was read, so that it has items.
func readSection(it Item) bool { return it.State == StateReported }

// judgeItems cleans and judges the sections of a report beyond its disks.
// Kinds the report does not carry are absent from the result and, so, left
// as they are in the database.
func judgeItems(rep *agentproto.HardwareReport) (items []Item, kinds []string) {
	add := func(kind string, in ...Item) {
		kinds = append(kinds, kind)
		items = append(items, in...)
	}
	if m := rep.Memory; m != nil {
		sec := sectionItem(KindMemory, m.Section, map[string]any{
			"ecc": txt(m.ECC), "slots": clampInt(m.Slots), "emptySlots": clampInt(m.EmptySlots),
		})
		add(KindMemory, sec)
		if readSection(sec) {
			add(KindMemoryModule, memoryModules(m.Modules)...)
		}
	}
	if b := rep.Board; b != nil {
		add(KindBoard, sectionItem(KindBoard, b.Section, map[string]any{
			"manufacturer": txt(b.Manufacturer), "product": txt(b.Product), "version": txt(b.Version),
		}))
	}
	if b := rep.Batteries; b != nil {
		facts := map[string]any{}
		if b.ACOnline != nil {
			facts["acOnline"] = *b.ACOnline
		}
		sec := sectionItem(KindBattery, b.Section, facts)
		its := []Item{sec}
		if readSection(sec) {
			for i, x := range b.Batteries {
				if i == agentproto.MaxBatteries {
					break
				}
				its = append(its, judgeBattery(x))
			}
		}
		add(KindBattery, its...)
	}
	if e := rep.Errors; e != nil {
		sec := sectionItem(KindMemoryErrors, e.Memory, nil)
		its := []Item{sec}
		if readSection(sec) {
			for i, c := range e.Counters {
				if i == agentproto.MaxCounters {
					break
				}
				its = append(its, judgeCounter(c))
			}
		}
		add(KindMemoryErrors, its...)
		if w := e.WHEA; w != nil {
			add(KindWHEA, judgeWHEA(w))
		}
	}
	if s := rep.Sensors; s != nil {
		sec := sectionItem(KindSensor, s.Section, nil)
		its := []Item{sec}
		if readSection(sec) {
			seen := map[string]int{}
			for i, x := range s.Sensors {
				if i == agentproto.MaxSensors {
					break
				}
				it := judgeSensor(x)
				// A chip may repeat a name; keys stay unique.
				seen[it.Key]++
				if n := seen[it.Key]; n > 1 {
					it.Key = fmt.Sprintf("%s#%d", it.Key, n)
				}
				its = append(its, it)
			}
		}
		add(KindSensor, its...)
	}
	if r := rep.RAID; r != nil {
		sec := sectionItem(KindRAID, r.Section, nil)
		its := []Item{sec}
		if readSection(sec) {
			seen := map[string]bool{}
			for i, a := range r.Arrays {
				if i == agentproto.MaxArrays {
					break
				}
				it := judgeArray(a)
				if it.Key == "" || seen[it.Key] {
					continue
				}
				seen[it.Key] = true
				its = append(its, it)
			}
		}
		add(KindRAID, its...)
	}
	if m := rep.MemTest; m != nil {
		// Not add(): the kind also holds volume scans, which a report does not
		// carry, so queueItems replaces only this row.
		items = append(items, judgeMemTest(m))
	}
	if h := rep.HardwareRAID; h != nil {
		its, ks := judgeHardwareRAID(h)
		kinds = append(kinds, ks...)
		items = append(items, its...)
	}
	if p := rep.Power; p != nil {
		sec := sectionItem(KindPSU, p.Section, nil)
		its := []Item{sec}
		if readSection(sec) {
			seen := map[string]int{}
			for i, x := range p.Supplies {
				if i == agentproto.MaxSupplies {
					break
				}
				it := judgeSupply(x)
				seen[it.Key]++
				if n := seen[it.Key]; n > 1 {
					it.Key = fmt.Sprintf("%s#%d", it.Key, n)
				}
				its = append(its, it)
			}
		}
		add(KindPSU, its...)
	}
	if c := rep.Controller; c != nil {
		add(KindController, sectionItem(KindController, c.Section, map[string]any{
			"ipmi": c.IPMI, "firmware": txt(c.Firmware), "vendor": txt(c.Vendor), "redfishHostInterface": c.RedfishHostInterface,
		}))
	}
	return items, kinds
}

func clampInt(n int) int { return max(0, min(n, 1<<16)) }

func memoryModules(in []agentproto.MemoryModule) []Item {
	var out []Item
	seen := map[string]int{}
	for i, m := range in {
		if i == agentproto.MaxModules {
			break
		}
		key := txt(m.Slot)
		if key == "" {
			key = fmt.Sprintf("slot %d", i+1)
		}
		seen[key]++
		if n := seen[key]; n > 1 {
			key = fmt.Sprintf("%s#%d", key, n)
		}
		out = append(out, Item{Kind: KindMemoryModule, Key: key, Label: key, State: StateReported, Facts: map[string]any{
			"sizeMb": max(0, min(m.SizeMB, 1<<24)), "speedMts": clampInt(m.SpeedMTs), "configuredSpeedMts": clampInt(m.ConfiguredSpeedMTs),
			"type": txt(m.Type), "formFactor": txt(m.FormFactor), "manufacturer": txt(m.Manufacturer), "partNumber": txt(m.PartNumber),
		}})
	}
	return out
}

// judgeBattery judges one battery by its wear: the share of its design
// capacity it can no longer hold. A battery whose capacities could not be
// read is unknown, with the reason the agent gave for the first it could not
// read, never healthy.
func judgeBattery(b agentproto.Battery) Item {
	name := txt(b.Name)
	if name == "" {
		name = "battery"
	}
	it := Item{Kind: KindBattery, Key: name, Label: name}
	status := b.Status
	switch status {
	case agentproto.BatteryCharging, agentproto.BatteryDischarging, agentproto.BatteryFull, agentproto.BatteryIdle:
	default:
		status = agentproto.BatteryUnknown
	}
	unit := b.Unit
	if unit != agentproto.UnitMWh && unit != agentproto.UnitMAh {
		unit = ""
	}
	it.Facts = map[string]any{
		"manufacturer": txt(b.Manufacturer), "model": txt(b.Model), "chemistry": txt(b.Chemistry), "unit": unit, "status": status,
		"designCapacity": numFact(b.DesignCapacity, 0, 1<<30), "fullCapacity": numFact(b.FullCapacity, 0, 1<<30),
		"cycles": numFact(b.Cycles, 0, 1<<24), "chargePercent": numFact(b.ChargePercent, 0, 100),
	}
	design, okD := factValue(b.DesignCapacity, 1, 1<<30)
	full, okF := factValue(b.FullCapacity, 1, 1<<30)
	if !okD || !okF {
		it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
		for _, f := range []agentproto.Fact{b.DesignCapacity, b.FullCapacity} {
			if f.State != agentproto.FactRead && agentproto.KnownReason(f.Reason) {
				it.State, it.Reason = StateUnknown, f.Reason
				break
			}
		}
		it.Detail = "The battery's capacity could not be read, so its wear is not known."
		return it
	}
	wear := math.Round(100 * (1 - float64(full)/float64(design)))
	wear = math.Max(0, math.Min(wear, 100))
	it.Metric = &wear
	it.Facts["wear"] = int(wear)
	switch {
	case wear >= BatteryWearFailing:
		it.State = StateFailing
		it.Detail = fmt.Sprintf("Holds %d%% of its design capacity: %d%% worn. Replace it.", 100-int(wear), int(wear))
	case wear >= BatteryWearWarning:
		it.State = StateWarning
		it.Detail = fmt.Sprintf("Holds %d%% of its design capacity: %d%% worn. Plan to replace it.", 100-int(wear), int(wear))
	default:
		it.State = StateHealthy
	}
	return it
}

// judgeCounter judges one memory controller's or DIMM's error counts:
// failing with any uncorrected error, warning from CorrectedWarning
// corrected ones since boot. Only a controller's own row (no "/" in its
// source) carries the alert metric, since its count already includes its
// DIMMs'.
func judgeCounter(c agentproto.ErrorCounter) Item {
	key := txt(c.Source)
	it := Item{Kind: KindMemoryErrors, Key: key, Label: txt(c.Label), Facts: map[string]any{
		"corrected": numFact(c.Corrected, 0, 1<<62), "uncorrected": numFact(c.Uncorrected, 0, 1<<62),
	}}
	ce, okC := factValue(c.Corrected, 0, 1<<62)
	ue, okU := factValue(c.Uncorrected, 0, 1<<62)
	if key == "" {
		it.Key = "unnamed"
	}
	if okU && ue > 0 {
		it.State = StateFailing
		it.Detail = fmt.Sprintf("%d uncorrected memory errors since the computer started.", ue)
	}
	if it.State == "" {
		switch {
		case okC && ce >= CorrectedWarning:
			it.State = StateWarning
			it.Detail = fmt.Sprintf("%d corrected memory errors since the computer started.", ce)
		case okC && okU:
			it.State = StateHealthy
		default:
			it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
		}
	}
	if okU && !strings.Contains(it.Key, "/") {
		v := float64(ue)
		it.Metric = &v
	}
	return it
}

// judgeWHEA judges the Windows hardware error events of the last week.
func judgeWHEA(w *agentproto.WHEAReport) Item {
	it := sectionItem(KindWHEA, w.Section, nil)
	if !readSection(it) {
		return it
	}
	ce, okC := factValue(w.Corrected, 0, 1<<40)
	ue, okU := factValue(w.Uncorrected, 0, 1<<40)
	it.Facts = map[string]any{
		"windowHours": clampInt(w.WindowHours), "corrected": numFact(w.Corrected, 0, 1<<40), "uncorrected": numFact(w.Uncorrected, 0, 1<<40),
	}
	if w.LatestAt != nil && !w.LatestAt.IsZero() && w.LatestAt.Before(time.Now().Add(24*time.Hour)) {
		it.Facts["latestAt"] = w.LatestAt.UTC().Format(time.RFC3339)
		it.Facts["latestId"] = clampInt(w.LatestID)
	}
	switch {
	case okU && ue > 0:
		it.State = StateFailing
		it.Detail = fmt.Sprintf("%d uncorrected hardware errors in the System log in the last %d days.", ue, clampInt(w.WindowHours)/24)
	case okC && ce >= WHEACorrectedWarning:
		it.State = StateWarning
		it.Detail = fmt.Sprintf("%d corrected hardware errors in the System log in the last %d days.", ce, clampInt(w.WindowHours)/24)
	case okC && okU:
		it.State = StateHealthy
	default:
		it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
	}
	if okU {
		v := float64(ue)
		it.Metric = &v
	}
	return it
}

// judgeSensor judges a sensor by its own limits: a temperature at or over its
// critical limit is failing, at or over its high limit a warning; a fan or
// sensor the chip calls faulty is failing (a fan) or unknown (a sensor). A
// throttle counter is reported: its count grows over a computer's life.
func judgeSensor(s agentproto.Sensor) Item {
	kind := s.Kind
	if kind != agentproto.SensorTemperature && kind != agentproto.SensorFan && kind != agentproto.SensorThrottle {
		kind = agentproto.SensorTemperature
	}
	name := txt(s.Name)
	if name == "" {
		name = "sensor"
	}
	chip := txt(s.Chip)
	key := kind + ":" + name
	if chip != "" {
		key = kind + ":" + chip + "/" + name
	}
	hi, lo := int64(1<<62), int64(0)
	switch kind {
	case agentproto.SensorTemperature:
		hi, lo = 150, -40
	case agentproto.SensorFan:
		hi = 100000
	}
	it := Item{Kind: KindSensor, Key: key, Label: name, Facts: map[string]any{
		"sensor": kind, "chip": chip, "value": numFact(s.Value, lo, hi), "fault": s.Fault,
	}}
	if kind == agentproto.SensorTemperature {
		if s.High.State != "" {
			it.Facts["high"] = numFact(s.High, -40, 150)
		}
		if s.Critical.State != "" {
			it.Facts["critical"] = numFact(s.Critical, -40, 150)
		}
	}
	v, ok := factValue(s.Value, lo, hi)
	if ok && kind != agentproto.SensorThrottle {
		// The history's number (slice 6); no alert watches a sensor's metric.
		m := float64(v)
		it.Metric = &m
	}
	switch {
	case kind == agentproto.SensorThrottle:
		it.State = StateReported
		if !ok {
			it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
		}
	case s.Fault && kind == agentproto.SensorFan:
		it.State, it.Detail = StateFailing, "The fan controller reports this fan as faulty."
	case s.Fault:
		it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
		it.Detail = "The chip reports this sensor as faulty."
	case !ok:
		it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
	case kind == agentproto.SensorFan:
		it.State = StateReported
	default:
		crit, okC := factValue(s.Critical, -40, 150)
		high, okH := factValue(s.High, -40, 150)
		switch {
		case okC && v >= crit:
			it.State, it.Detail = StateFailing, fmt.Sprintf("%d °C, at or over its critical limit of %d °C.", v, crit)
		case okH && v >= high:
			it.State, it.Detail = StateWarning, fmt.Sprintf("%d °C, at or over its high limit of %d °C.", v, high)
		case okC || okH:
			it.State = StateHealthy
		default:
			// No limits to judge by: the temperature is shown, not judged.
			it.State = StateReported
		}
	}
	return it
}

// judgeArray judges one software RAID array: failing when it is inactive or
// has members missing; a warning while it rebuilds or reshapes after a
// failure; healthy otherwise (a routine check or resync of a whole array is
// not a fault).
func judgeArray(a agentproto.RAIDArray) Item {
	name := txt(a.Name)
	it := Item{Kind: KindRAID, Key: name, Label: name, Facts: map[string]any{
		"level": txt(a.Level), "devices": clampInt(a.Devices), "degraded": clampInt(a.Degraded), "active": a.Active,
		"action": txt(a.Action), "progress": max(-1, min(a.Progress, 100)),
	}}
	switch {
	case !a.Active:
		it.State, it.Detail = StateFailing, "The array is inactive."
	case a.Degraded > 0:
		it.State = StateFailing
		it.Detail = fmt.Sprintf("%d of %d members missing.", clampInt(a.Degraded), clampInt(a.Devices))
	case a.Action == "recover" || a.Action == "reshape":
		it.State, it.Detail = StateWarning, "The array is rebuilding."
	default:
		it.State = StateHealthy
	}
	return it
}

// supplySources are where a power supply's reading came from.
var supplySources = map[string]string{agentproto.SourceSMBIOS: "smbios", agentproto.SourceIPMI: "ipmi", agentproto.SourceRedfish: "redfish"}

// judgeSupply judges one power supply by the status its source gives: a
// critical one is failing, a non-critical one, or one that is not connected
// to mains power, a warning, an OK one healthy. An empty bay is reported, not
// judged; a status the source did not give is unknown. A firmware's status
// (SMBIOS) is as old as the firmware's last update of it, which the console
// says; the controller's (IPMI) is read now.
func judgeSupply(p agentproto.PowerSupply) Item {
	name := txt(p.Name)
	if name == "" {
		name = "power supply"
	}
	source := supplySources[p.Source]
	if source == "" {
		source = "smbios"
	}
	it := Item{Kind: KindPSU, Key: source + ":" + name, Label: name, Facts: map[string]any{
		"source": source, "manufacturer": txt(p.Manufacturer), "model": txt(p.Model), "maxWatts": clampInt(p.MaxWatts),
		"status": p.Status, "unplugged": p.Unplugged,
	}}
	switch p.Status {
	case agentproto.SupplyCritical:
		it.State, it.Detail = StateFailing, "The power supply reports a critical status."
	case agentproto.SupplyNonCrit:
		it.State, it.Detail = StateWarning, "The power supply reports a non-critical status."
	case agentproto.SupplyOK:
		it.State = StateHealthy
	case agentproto.SupplyNotPresent:
		it.State = StateReported
		it.Facts["unplugged"] = false
	default:
		it.State, it.Reason = StateUnknown, agentproto.ReasonNotValid
		it.Facts["status"] = agentproto.SupplyUnknown
	}
	if what := txt(p.Detail); what != "" {
		it.Facts["detail"] = what
		if it.Detail != "" {
			it.Detail = "The power supply reports: " + what + "."
		}
	}
	if p.Unplugged && p.Status != agentproto.SupplyNotPresent {
		switch it.State {
		case StateHealthy:
			it.State, it.Detail = StateWarning, "The power supply is not connected to mains power."
		case StateWarning:
			it.Detail += " It is not connected to mains power."
		}
	}
	return it
}

// judgeMemTest judges the Windows Memory Diagnostic's newest result. A test
// that found errors is failing and counts as a hardware error (metric 1); one
// that found none is healthy (metric 0).
func judgeMemTest(m *agentproto.MemTestReport) Item {
	it := Item{Kind: KindDiagnostic, Key: "memtest", Label: "Memory test", Facts: map[string]any{"errors": m.Errors}}
	if m.At != nil {
		it.Facts["at"] = m.At.UTC().Format(time.RFC3339)
	}
	zero, one := 0.0, 1.0
	if m.Errors {
		it.State, it.Detail, it.Metric = StateFailing, "The Windows Memory Diagnostic found memory errors.", &one
	} else {
		it.State, it.Metric = StateHealthy, &zero
	}
	return it
}
