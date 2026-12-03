package hardware

import (
	"os"
	"path/filepath"
	"regexp"
	"sort"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// What Linux exposes in sysfs and procfs: batteries (power_supply), memory
// error counters (EDAC), temperatures and fans (hwmon), thermal zones, the
// processor's throttle counters and software RAID (/proc/mdstat). Every
// reader takes the root the paths are under (the collector's root, "" for
// the machine's own), so tests read fixture trees. They are plain Go and
// build everywhere; only Linux's reader calls them on a real machine.

// sysText reads a small sysfs or procfs file; "" when it cannot be read.
func sysText(path string) string {
	b, err := os.ReadFile(path) //nolint:gosec // sysfs and procfs, under the collector's root
	if err != nil {
		return ""
	}
	return strings.TrimSpace(string(b))
}

// sysInt reads an integer file; ok is false when it is missing or not a
// number (some drivers answer "Not Available" or an error text).
func sysInt(path string) (int64, bool) {
	n, err := strconv.ParseInt(sysText(path), 10, 64)
	return n, err == nil
}

func sysDirs(pattern string) []string {
	m, _ := filepath.Glob(pattern)
	sort.Slice(m, func(i, j int) bool { return natural(m[i]) < natural(m[j]) })
	return m
}

// natural pads the numbers of a path so that mc2 sorts before mc10.
var digits = regexp.MustCompile(`\d+`)

func natural(s string) string {
	return digits.ReplaceAllStringFunc(s, func(d string) string {
		if len(d) >= 8 {
			return d
		}
		return strings.Repeat("0", 8-len(d)) + d
	})
}

// ---------------------------------------------------------------------------
// Batteries
// ---------------------------------------------------------------------------

// readPowerSupply reads the batteries and the mains state from
// /sys/class/power_supply. Where there is no battery the report is
// unsupported (no_battery). Capacities are the kernel's micro-watt-hours
// (energy_*) or micro-amp-hours (charge_*), in milli-units here.
func readPowerSupply(root string) *agentproto.BatteryReport {
	rep := &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactRead}}
	for _, dir := range sysDirs(filepath.Join(root, "/sys/class/power_supply", "*")) {
		switch sysText(filepath.Join(dir, "type")) {
		case "Mains", "USB":
			if on, ok := sysInt(filepath.Join(dir, "online")); ok && sysText(filepath.Join(dir, "type")) == "Mains" {
				v := on == 1
				if rep.ACOnline == nil || v {
					rep.ACOnline = &v
				}
			}
		case "Battery":
			// Batteries of peripherals (a mouse, a headset) are not the
			// computer's.
			if sysText(filepath.Join(dir, "scope")) == "Device" {
				continue
			}
			if present, ok := sysInt(filepath.Join(dir, "present")); ok && present == 0 {
				continue
			}
			if len(rep.Batteries) < agentproto.MaxBatteries {
				rep.Batteries = append(rep.Batteries, readSupplyBattery(dir))
			}
		}
	}
	if len(rep.Batteries) == 0 {
		return &agentproto.BatteryReport{
			Section:  agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNoBattery},
			ACOnline: rep.ACOnline,
		}
	}
	return rep
}

// readSupplyBattery reads one power_supply battery.
func readSupplyBattery(dir string) agentproto.Battery {
	b := agentproto.Battery{
		Name:         filepath.Base(dir),
		Manufacturer: cleanSMB(sysText(filepath.Join(dir, "manufacturer"))),
		Model:        cleanSMB(sysText(filepath.Join(dir, "model_name"))),
		Chemistry:    cleanSMB(sysText(filepath.Join(dir, "technology"))),
		Status:       batteryStatus(sysText(filepath.Join(dir, "status"))),
	}
	// energy_* are µWh; charge_* are µAh. A battery has one or the other.
	prefix := "energy_"
	b.Unit = agentproto.UnitMWh
	if _, ok := sysInt(filepath.Join(dir, "energy_full_design")); !ok {
		prefix, b.Unit = "charge_", agentproto.UnitMAh
	}
	b.DesignCapacity = milli(filepath.Join(dir, prefix+"full_design"))
	b.FullCapacity = milli(filepath.Join(dir, prefix+"full"))
	if _, ok := sysInt(filepath.Join(dir, prefix+"full_design")); !ok {
		b.Unit = ""
	}
	// Linux counts cycles only where the driver knows; many report 0 or no
	// file at all.
	switch n, ok := sysInt(filepath.Join(dir, "cycle_count")); {
	case !ok:
		b.Cycles = agentproto.NotRead(agentproto.FactUnsupported, agentproto.ReasonNotKept)
	case n <= 0:
		b.Cycles = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	default:
		b.Cycles = agentproto.Read(n)
	}
	if n, ok := sysInt(filepath.Join(dir, "capacity")); ok && n >= 0 && n <= 100 {
		b.ChargePercent = agentproto.Read(n)
	} else {
		b.ChargePercent = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	}
	return b
}

// milli reads a file in micro-units as milli-units; a missing file is
// unsupported, a zero or negative value unknown.
func milli(path string) agentproto.Fact {
	n, ok := sysInt(path)
	switch {
	case !ok:
		return agentproto.NotRead(agentproto.FactUnsupported, agentproto.ReasonNotKept)
	case n <= 0:
		return agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	}
	return agentproto.Read(n / 1000)
}

func batteryStatus(s string) string {
	switch strings.ToLower(s) {
	case "charging":
		return agentproto.BatteryCharging
	case "discharging":
		return agentproto.BatteryDischarging
	case "full":
		return agentproto.BatteryFull
	case "not charging":
		return agentproto.BatteryIdle
	}
	return agentproto.BatteryUnknown
}

// ---------------------------------------------------------------------------
// Memory error counters (EDAC)
// ---------------------------------------------------------------------------

// readEDAC reads the corrected and uncorrected error counts of each memory
// controller and DIMM from /sys/devices/system/edac/mc. A kernel without
// EDAC for this memory has no such directory: unavailable (no_edac), since
// the counters exist only where the platform's EDAC driver loaded.
func readEDAC(root string) (agentproto.Section, []agentproto.ErrorCounter) {
	mcs := sysDirs(filepath.Join(root, "/sys/devices/system/edac/mc/mc[0-9]*"))
	if len(mcs) == 0 {
		return agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoEDAC}, nil
	}
	var out []agentproto.ErrorCounter
	add := func(c agentproto.ErrorCounter) {
		if len(out) < agentproto.MaxCounters {
			out = append(out, c)
		}
	}
	for _, mc := range mcs {
		name := filepath.Base(mc)
		add(agentproto.ErrorCounter{
			Source: name, Label: cleanSMB(sysText(filepath.Join(mc, "mc_name"))),
			Corrected: count(filepath.Join(mc, "ce_count")), Uncorrected: count(filepath.Join(mc, "ue_count")),
		})
		// DIMMs: dimmN/ in current kernels. The csrow layout of old ones is
		// summed in the controller's own counts.
		for _, d := range sysDirs(filepath.Join(mc, "dimm[0-9]*")) {
			add(agentproto.ErrorCounter{
				Source: name + "/" + filepath.Base(d), Label: cleanSMB(sysText(filepath.Join(d, "dimm_label"))),
				Corrected: count(filepath.Join(d, "dimm_ce_count")), Uncorrected: count(filepath.Join(d, "dimm_ue_count")),
			})
		}
	}
	return agentproto.Section{State: agentproto.FactRead}, out
}

// count reads a counter; one that cannot be read is unknown, never 0.
func count(path string) agentproto.Fact {
	n, ok := sysInt(path)
	if !ok || n < 0 {
		return agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	}
	return agentproto.Read(n)
}

// ---------------------------------------------------------------------------
// Temperatures, fans and throttling
// ---------------------------------------------------------------------------

// readSensors reads hwmon's temperatures and fans, thermal zones that no
// hwmon chip already shows, and the processor's throttle counters. Without
// any it says unavailable (no_sensors): the machine may have sensors the
// kernel has no driver for.
func readSensors(root string) *agentproto.SensorReport {
	rep := &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactRead}}
	add := func(s agentproto.Sensor) {
		if len(rep.Sensors) < agentproto.MaxSensors {
			rep.Sensors = append(rep.Sensors, s)
		}
	}
	for _, chip := range sysDirs(filepath.Join(root, "/sys/class/hwmon/hwmon[0-9]*")) {
		name := cleanSMB(sysText(filepath.Join(chip, "name")))
		for _, f := range sysDirs(filepath.Join(chip, "temp[0-9]*_input")) {
			base := strings.TrimSuffix(f, "_input")
			s := agentproto.Sensor{Kind: agentproto.SensorTemperature, Chip: name, Name: sensorName(base, "temp")}
			s.Value = milliCelsius(f)
			if s.Value.State == "" {
				s.Value = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
			}
			s.High = milliCelsius(base + "_max")
			s.Critical = milliCelsius(base + "_crit")
			if n, ok := sysInt(base + "_fault"); ok && n != 0 {
				s.Fault = true
			}
			add(s)
		}
		for _, f := range sysDirs(filepath.Join(chip, "fan[0-9]*_input")) {
			base := strings.TrimSuffix(f, "_input")
			s := agentproto.Sensor{Kind: agentproto.SensorFan, Chip: name, Name: sensorName(base, "fan")}
			if n, ok := sysInt(f); ok && n >= 0 {
				s.Value = agentproto.Read(n)
			} else {
				s.Value = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
			}
			if n, ok := sysInt(base + "_fault"); ok && n != 0 {
				s.Fault = true
			}
			add(s)
		}
	}
	// Thermal zones are what ACPI and the platform expose; a hwmon chip
	// often shows the same zone, so a zone is added only when no chip
	// reported a temperature.
	if !hasKind(rep.Sensors, agentproto.SensorTemperature) {
		for _, z := range sysDirs(filepath.Join(root, "/sys/class/thermal/thermal_zone[0-9]*")) {
			s := agentproto.Sensor{
				Kind: agentproto.SensorTemperature, Chip: "thermal", Name: cleanSMB(sysText(filepath.Join(z, "type"))),
				Value: milliCelsius(filepath.Join(z, "temp")),
			}
			if s.Value.State == "" {
				s.Value = agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
			}
			if s.Name == "" {
				s.Name = filepath.Base(z)
			}
			add(s)
		}
	}
	// Intel's throttle counters (kernel 3.x and later): the sum of the cores'
	// events since boot, and the largest package count.
	var core, pkg int64
	var have bool
	for _, c := range sysDirs(filepath.Join(root, "/sys/devices/system/cpu/cpu[0-9]*/thermal_throttle")) {
		if n, ok := sysInt(filepath.Join(c, "core_throttle_count")); ok {
			core += n
			have = true
		}
		if n, ok := sysInt(filepath.Join(c, "package_throttle_count")); ok {
			pkg = max(pkg, n)
			have = true
		}
	}
	if have {
		add(agentproto.Sensor{Kind: agentproto.SensorThrottle, Chip: "cpu", Name: "Core throttle events", Value: agentproto.Read(core)})
		add(agentproto.Sensor{Kind: agentproto.SensorThrottle, Chip: "cpu", Name: "Package throttle events", Value: agentproto.Read(pkg)})
	}
	if len(rep.Sensors) == 0 {
		return &agentproto.SensorReport{Section: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoSensors}}
	}
	return rep
}

func hasKind(s []agentproto.Sensor, kind string) bool {
	for _, x := range s {
		if x.Kind == kind {
			return true
		}
	}
	return false
}

// sensorName is the chip's label for a sensor ("Package id 0"), else its
// file's name ("temp1").
func sensorName(base, fallback string) string {
	if l := cleanSMB(sysText(base + "_label")); l != "" {
		return l
	}
	return filepath.Base(base)
}

// milliCelsius reads a temperature file in millidegrees as °C. A reading
// outside what a sensor can mean (a chip that answers -128000 or 0 for "no
// sensor") is unknown, not a temperature.
func milliCelsius(path string) agentproto.Fact {
	n, ok := sysInt(path)
	if !ok {
		return agentproto.Fact{}
	}
	c := n / 1000
	if c <= -40 || c > 150 || (n == 0 && strings.HasSuffix(path, "_input")) {
		return agentproto.NotRead(agentproto.FactUnknown, agentproto.ReasonNotValid)
	}
	return agentproto.Read(c)
}

// ---------------------------------------------------------------------------
// Software RAID
// ---------------------------------------------------------------------------

var (
	mdLine     = regexp.MustCompile(`^(md\d+)\s*:\s*(active|inactive)(?:\s+\([^)]*\))?\s*(.*)$`)
	mdMembers  = regexp.MustCompile(`\[(\d+)/(\d+)\]`)
	mdProgress = regexp.MustCompile(`(resync|recovery|reshape|check|repair)\s*=\s*([0-9.]+)%`)
)

// readMDStat reads Linux software RAID from /proc/mdstat. No arrays gives a
// nil report: a computer with none is not "unsupported" for it.
func readMDStat(root string) *agentproto.RAIDReport {
	arrays := parseMDStat(sysText(filepath.Join(root, "/proc/mdstat")))
	if len(arrays) == 0 {
		return nil
	}
	return &agentproto.RAIDReport{Section: agentproto.Section{State: agentproto.FactRead}, Arrays: arrays}
}

// parseMDStat reads the arrays of /proc/mdstat. Each array is a line
// "md0 : active raid1 sdb1[1] sda1[0]" followed by a line that ends "[2/2]
// [UU]" (devices wanted and working) and, while it works, a progress line.
func parseMDStat(text string) []agentproto.RAIDArray {
	var out []agentproto.RAIDArray
	lines := strings.Split(text, "\n")
	for i := 0; i < len(lines); i++ {
		m := mdLine.FindStringSubmatch(lines[i])
		if m == nil || len(out) == agentproto.MaxArrays {
			continue
		}
		a := agentproto.RAIDArray{Name: m[1], Active: m[2] == "active", Progress: -1}
		for _, f := range strings.Fields(m[3]) {
			if strings.HasPrefix(f, "raid") || f == "linear" || f == "multipath" {
				a.Level = f
				break
			}
		}
		// The array's own lines follow until a blank one.
		for j := i + 1; j < len(lines) && strings.TrimSpace(lines[j]) != ""; j++ {
			if mm := mdMembers.FindStringSubmatch(lines[j]); mm != nil {
				want, _ := strconv.Atoi(mm[1])
				have, _ := strconv.Atoi(mm[2])
				a.Devices, a.Degraded = want, max(want-have, 0)
			}
			if p := mdProgress.FindStringSubmatch(lines[j]); p != nil {
				a.Action = map[string]string{"recovery": "recover"}[p[1]]
				if a.Action == "" {
					a.Action = p[1]
				}
				if f, err := strconv.ParseFloat(p[2], 64); err == nil {
					a.Progress = int(f)
				}
			}
		}
		if a.Action == "" {
			a.Action = "idle"
		}
		out = append(out, a)
	}
	return out
}
