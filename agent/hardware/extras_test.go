package hardware

import (
	"context"
	"encoding/binary"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/inventory"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// smbios builds an SMBIOS structure: its formatted area (type, length,
// handle and fields) then its strings.
func smbios(typ byte, fields []byte, strs ...string) []byte {
	b := append([]byte{typ, byte(4 + len(fields)), 0, 0}, fields...)
	if len(strs) == 0 {
		return append(b, 0, 0)
	}
	for _, s := range strs {
		b = append(append(b, s...), 0)
	}
	return append(b, 0)
}

// memDevice is a type 17 structure with the offsets ADR-0065 reads.
func memDevice(sizeField uint16, formFactor, memType byte, speed, configured uint16, locator, maker, part string) []byte {
	f := make([]byte, 0x22-4)
	binary.LittleEndian.PutUint16(f[0x0c-4:], sizeField)
	f[0x0e-4] = formFactor
	f[0x12-4] = memType
	binary.LittleEndian.PutUint16(f[0x15-4:], speed)
	binary.LittleEndian.PutUint16(f[0x20-4:], configured)
	// SMBIOS strings are never empty: a field with none holds index 0.
	var strs []string
	for off, v := range map[int]string{0x10: locator, 0x17: maker, 0x1a: part} {
		if v != "" {
			strs = append(strs, v)
			f[off-4] = byte(len(strs))
		}
	}
	return smbios(17, f, strs...)
}

func TestParseSMBIOSRealVMwareTable(t *testing.T) {
	// The memory and board structures of a VMware20,1 virtual machine's real
	// table, serial numbers replaced.
	table, err := os.ReadFile("testdata/vmware20-1-smbios-memory-board.bin")
	if err != nil {
		t.Fatal(err)
	}
	mem, board := parseSMBIOS(table)
	if mem == nil || board == nil {
		t.Fatalf("memory %v, board %v", mem, board)
	}
	if board.Manufacturer != "Intel Corporation" || board.Product != "440BX Desktop Reference Platform" {
		t.Errorf("board %+v", board)
	}
	if len(mem.Modules) == 0 || mem.Modules[0].SizeMB != 16384 || mem.Modules[0].Manufacturer != "VMware Virtual RAM" {
		t.Errorf("modules %+v", mem.Modules)
	}
	if mem.Slots < len(mem.Modules) {
		t.Errorf("slots %d, modules %d", mem.Slots, len(mem.Modules))
	}
	if mem.State != agentproto.FactRead {
		t.Errorf("state %q", mem.State)
	}
}

func TestParseSMBIOSModules(t *testing.T) {
	array := make([]byte, 0x17-4)
	array[5-4], array[6-4] = 3, 5 // system memory, single-bit ECC
	var table []byte
	table = append(table, smbios(2, []byte{1, 2, 3}, "ASUSTeK", "PRIME B550", "Rev 1.xx")...)
	table = append(table, smbios(16, array)...)
	table = append(table, memDevice(16384, 0x09, 0x1a, 3200, 2933, "DIMM_A1", "Samsung", "M393A2K43DB3-CWE")...)
	table = append(table, memDevice(0, 0x09, 0x02, 0, 0, "DIMM_A2", "", "")...) // empty slot
	table = append(table, memDevice(8192, 0x0d, 0x22, 0xffff, 0xffff, "DIMM_B1", "Micron", "None")...)
	table = append(table, smbios(127, nil)...)

	ex := table
	mem, board := parseSMBIOS(ex)
	if mem == nil || board == nil {
		t.Fatal("no sections")
	}
	if mem.ECC != "single-bit ECC" || mem.Slots != 3 || mem.EmptySlots != 1 || len(mem.Modules) != 2 {
		t.Fatalf("memory %+v", mem)
	}
	m := mem.Modules[0]
	if m.Slot != "DIMM_A1" || m.SizeMB != 16384 || m.Type != "DDR4" || m.FormFactor != "DIMM" || m.SpeedMTs != 3200 ||
		m.ConfiguredSpeedMTs != 2933 || m.Manufacturer != "Samsung" || m.PartNumber != "M393A2K43DB3-CWE" {
		t.Errorf("module %+v", m)
	}
	if mem.Modules[1].Type != "DDR5" || mem.Modules[1].PartNumber != "" || mem.Modules[1].FormFactor != "SODIMM" {
		t.Errorf("module 2 %+v", mem.Modules[1])
	}
	if board.Manufacturer != "ASUSTeK" || board.Version != "Rev 1.xx" {
		t.Errorf("board %+v", board)
	}
}

func TestParseSMBIOSSizesAndTruncation(t *testing.T) {
	// Bit 15 of the size says kilobytes; 0xFFFF says not known.
	table := append(memDevice(0x8000|2048, 0x09, 0x1a, 1, 1, "A", "", ""), memDevice(0xffff, 0x09, 0x1a, 1, 1, "B", "", "")...)
	mem, _ := parseSMBIOS(table)
	if mem == nil || len(mem.Modules) != 2 || mem.Modules[0].SizeMB != 2 || mem.Modules[1].SizeMB != 0 {
		t.Fatalf("%+v", mem)
	}
	// A table cut anywhere gives the structures before the cut and never
	// panics.
	real, _ := os.ReadFile("testdata/vmware20-1-smbios-memory-board.bin")
	for n := 0; n < len(real); n += 7 {
		parseSMBIOS(real[:n])
	}
	if m, b := parseSMBIOS(nil); m != nil || b != nil {
		t.Error("an empty table gave sections")
	}
	if m, _ := parseSMBIOS([]byte{17, 200, 0, 0, 1}); m != nil {
		t.Error("a structure longer than the table gave a section")
	}
}

func TestWindowsBatteryStructures(t *testing.T) {
	// BATTERY_INFORMATION of a laptop battery: system battery, rechargeable,
	// chemistry LION, designed 57,000 mWh, full 43,320, 312 cycles.
	info := make([]byte, batteryInformationSize)
	binary.LittleEndian.PutUint32(info[0:], batterySystem|0x4) // BATTERY_SYSTEM_BATTERY | BATTERY_IS_SHORT_TERM? (bit ignored)
	copy(info[8:], "LION")
	binary.LittleEndian.PutUint32(info[12:], 57000)
	binary.LittleEndian.PutUint32(info[16:], 43320)
	binary.LittleEndian.PutUint32(info[32:], 312)
	status := make([]byte, batteryStatusSize)
	binary.LittleEndian.PutUint32(status[0:], batteryOnLine|batteryCharging)
	binary.LittleEndian.PutUint32(status[4:], 21660)
	bi, err := parseBatteryInformation(info)
	if err != nil {
		t.Fatal(err)
	}
	bs, err := parseBatteryStatus(status)
	if err != nil {
		t.Fatal(err)
	}
	b := windowsBattery("battery0", bi, &bs)
	if b.Chemistry != "LION" || *b.DesignCapacity.Value != 57000 || *b.FullCapacity.Value != 43320 || *b.Cycles.Value != 312 ||
		b.Unit != agentproto.UnitMWh || b.Status != agentproto.BatteryCharging || *b.ChargePercent.Value != 50 {
		t.Errorf("%+v", b)
	}

	// A battery that does not count cycles, with capacities in a relative
	// unit: nothing to compute wear from, and it says so.
	binary.LittleEndian.PutUint32(info[0:], batterySystem|batteryCapacityRelative)
	binary.LittleEndian.PutUint32(info[32:], 0)
	bi, _ = parseBatteryInformation(info)
	b = windowsBattery("battery0", bi, nil)
	if b.DesignCapacity.State != agentproto.FactUnknown || b.Cycles.State != agentproto.FactUnsupported || b.Unit != "" ||
		b.ChargePercent.State != agentproto.FactUnknown {
		t.Errorf("relative %+v", b)
	}
	if _, err := parseBatteryInformation(info[:10]); err == nil {
		t.Error("a short answer parsed")
	}
	if _, err := parseBatteryStatus(status[:4]); err == nil {
		t.Error("a short status parsed")
	}
}

// tree writes files under a temp root.
func tree(t *testing.T, files map[string]string) string {
	t.Helper()
	root := t.TempDir()
	for p, c := range files {
		full := filepath.Join(root, p)
		if err := os.MkdirAll(filepath.Dir(full), 0o755); err != nil {
			t.Fatal(err)
		}
		if err := os.WriteFile(full, []byte(c+"\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	return root
}

func TestReadPowerSupply(t *testing.T) {
	// A laptop's /sys/class/power_supply as ThinkPads expose it: a mains
	// adapter and BAT0 in energy units, plus a wireless mouse's battery that
	// is not the computer's.
	root := tree(t, map[string]string{
		"sys/class/power_supply/AC/type":                  "Mains",
		"sys/class/power_supply/AC/online":                "0",
		"sys/class/power_supply/BAT0/type":                "Battery",
		"sys/class/power_supply/BAT0/present":             "1",
		"sys/class/power_supply/BAT0/status":              "Discharging",
		"sys/class/power_supply/BAT0/technology":          "Li-ion",
		"sys/class/power_supply/BAT0/cycle_count":         "412",
		"sys/class/power_supply/BAT0/energy_full_design":  "57000000",
		"sys/class/power_supply/BAT0/energy_full":         "41040000",
		"sys/class/power_supply/BAT0/capacity":            "87",
		"sys/class/power_supply/BAT0/manufacturer":        "SMP",
		"sys/class/power_supply/BAT0/model_name":          "01AV430",
		"sys/class/power_supply/hidpp_battery_0/type":     "Battery",
		"sys/class/power_supply/hidpp_battery_0/scope":    "Device",
		"sys/class/power_supply/hidpp_battery_0/capacity": "40",
		"sys/class/power_supply/BAT1/type":                "Battery",
		"sys/class/power_supply/BAT1/present":             "0",
		"sys/class/power_supply/BAT1/energy_full_design":  "0",
	})
	rep := readPowerSupply(root)
	if rep.State != agentproto.FactRead || len(rep.Batteries) != 1 || rep.ACOnline == nil || *rep.ACOnline {
		t.Fatalf("%+v", rep)
	}
	b := rep.Batteries[0]
	if b.Name != "BAT0" || b.Unit != agentproto.UnitMWh || *b.DesignCapacity.Value != 57000 || *b.FullCapacity.Value != 41040 ||
		*b.Cycles.Value != 412 || *b.ChargePercent.Value != 87 || b.Status != agentproto.BatteryDischarging || b.Manufacturer != "SMP" {
		t.Errorf("%+v", b)
	}
}

func TestReadPowerSupplyChargeUnitsAndNoCycles(t *testing.T) {
	root := tree(t, map[string]string{
		"sys/class/power_supply/BAT0/type":               "Battery",
		"sys/class/power_supply/BAT0/status":             "Full",
		"sys/class/power_supply/BAT0/charge_full_design": "4000000",
		"sys/class/power_supply/BAT0/charge_full":        "3900000",
		"sys/class/power_supply/BAT0/cycle_count":        "0",
	})
	b := readPowerSupply(root).Batteries[0]
	if b.Unit != agentproto.UnitMAh || *b.DesignCapacity.Value != 4000 || b.Cycles.State != agentproto.FactUnknown ||
		b.ChargePercent.State != agentproto.FactUnknown {
		t.Errorf("%+v", b)
	}
}

func TestReadPowerSupplyNoBatteryIsUnsupported(t *testing.T) {
	// This is what a virtual machine or a desktop shows: only the mains
	// adapter (a VMware guest has "ACAD").
	root := tree(t, map[string]string{
		"sys/class/power_supply/ACAD/type":   "Mains",
		"sys/class/power_supply/ACAD/online": "1",
	})
	rep := readPowerSupply(root)
	if rep.State != agentproto.FactUnsupported || rep.Reason != agentproto.ReasonNoBattery || len(rep.Batteries) != 0 {
		t.Errorf("%+v", rep)
	}
	if rep := readPowerSupply(t.TempDir()); rep.State != agentproto.FactUnsupported {
		t.Errorf("empty root %+v", rep)
	}
}

func TestReadEDAC(t *testing.T) {
	root := tree(t, map[string]string{
		"sys/devices/system/edac/mc/mc0/mc_name":             "Skylake Socket#0 IMC#0",
		"sys/devices/system/edac/mc/mc0/ce_count":            "3",
		"sys/devices/system/edac/mc/mc0/ue_count":            "0",
		"sys/devices/system/edac/mc/mc0/dimm0/dimm_label":    "CPU_SrcID#0_Ha#0_Chan#0_DIMM#0",
		"sys/devices/system/edac/mc/mc0/dimm0/dimm_ce_count": "3",
		"sys/devices/system/edac/mc/mc0/dimm0/dimm_ue_count": "0",
		"sys/devices/system/edac/mc/mc10/ce_count":           "Not Available",
		"sys/devices/system/edac/mc/mc10/ue_count":           "1",
	})
	sec, c := readEDAC(root)
	if sec.State != agentproto.FactRead || len(c) != 3 {
		t.Fatalf("%+v %+v", sec, c)
	}
	if c[0].Source != "mc0" || *c[0].Corrected.Value != 3 || *c[0].Uncorrected.Value != 0 || c[1].Source != "mc0/dimm0" || c[1].Label == "" {
		t.Errorf("%+v", c)
	}
	// mc10 sorts after mc0, and a counter that cannot be read is unknown,
	// never 0.
	if c[2].Source != "mc10" || c[2].Corrected.State != agentproto.FactUnknown || *c[2].Uncorrected.Value != 1 {
		t.Errorf("%+v", c[2])
	}
}

func TestReadEDACAbsentIsUnavailable(t *testing.T) {
	sec, c := readEDAC(t.TempDir())
	if sec.State != agentproto.FactUnavailable || sec.Reason != agentproto.ReasonNoEDAC || len(c) != 0 {
		t.Errorf("%+v", sec)
	}
}

func TestReadSensors(t *testing.T) {
	root := tree(t, map[string]string{
		"sys/class/hwmon/hwmon0/name":                                         "coretemp",
		"sys/class/hwmon/hwmon0/temp1_input":                                  "54000",
		"sys/class/hwmon/hwmon0/temp1_label":                                  "Package id 0",
		"sys/class/hwmon/hwmon0/temp1_max":                                    "100000",
		"sys/class/hwmon/hwmon0/temp1_crit":                                   "105000",
		"sys/class/hwmon/hwmon0/temp2_input":                                  "-128000",
		"sys/class/hwmon/hwmon1/name":                                         "nct6775",
		"sys/class/hwmon/hwmon1/fan1_input":                                   "1180",
		"sys/class/hwmon/hwmon1/fan2_input":                                   "0",
		"sys/class/hwmon/hwmon1/fan2_fault":                                   "1",
		"sys/class/hwmon/hwmon2/name":                                         "ACAD",
		"sys/class/thermal/thermal_zone0/type":                                "acpitz",
		"sys/class/thermal/thermal_zone0/temp":                                "27800",
		"sys/devices/system/cpu/cpu0/thermal_throttle/core_throttle_count":    "2",
		"sys/devices/system/cpu/cpu1/thermal_throttle/core_throttle_count":    "3",
		"sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_count": "5",
	})
	rep := readSensors(root)
	if rep.State != agentproto.FactRead {
		t.Fatalf("%+v", rep)
	}
	by := map[string]agentproto.Sensor{}
	for _, s := range rep.Sensors {
		by[s.Chip+"/"+s.Name] = s
	}
	if s := by["coretemp/Package id 0"]; *s.Value.Value != 54 || *s.High.Value != 100 || *s.Critical.Value != 105 {
		t.Errorf("package %+v", s)
	}
	// A chip's -128 °C is "no sensor", not a temperature.
	if s := by["coretemp/temp2"]; s.Value.State != agentproto.FactUnknown {
		t.Errorf("temp2 %+v", s)
	}
	if s := by["nct6775/fan1"]; s.Kind != agentproto.SensorFan || *s.Value.Value != 1180 || s.Fault {
		t.Errorf("fan1 %+v", s)
	}
	if s := by["nct6775/fan2"]; !s.Fault {
		t.Errorf("fan2 %+v", s)
	}
	if _, ok := by["thermal/acpitz"]; ok {
		t.Error("a thermal zone was added though hwmon has temperatures")
	}
	if s := by["cpu/Core throttle events"]; *s.Value.Value != 5 {
		t.Errorf("core throttle %+v", s)
	}
	if s := by["cpu/Package throttle events"]; *s.Value.Value != 5 {
		t.Errorf("package throttle %+v", s)
	}
}

func TestReadSensorsThermalZoneFallbackAndNone(t *testing.T) {
	root := tree(t, map[string]string{
		"sys/class/thermal/thermal_zone0/type": "acpitz",
		"sys/class/thermal/thermal_zone0/temp": "27800",
	})
	rep := readSensors(root)
	if rep.State != agentproto.FactRead || len(rep.Sensors) != 1 || *rep.Sensors[0].Value.Value != 27 {
		t.Errorf("%+v", rep)
	}
	// This host's real /sys has an ACAD hwmon chip with no sensors: nothing
	// to read, which says unavailable, not healthy.
	none := tree(t, map[string]string{"sys/class/hwmon/hwmon0/name": "ACAD"})
	if rep := readSensors(none); rep.State != agentproto.FactUnavailable || rep.Reason != agentproto.ReasonNoSensors {
		t.Errorf("%+v", rep)
	}
}

const mdstatSample = `Personalities : [raid1] [raid6] [raid5] [raid4]
md1 : active raid1 sdb2[1] sda2[0]
      136448 blocks [2/2] [UU]

md2 : active raid1 sdb3[1] sda3[0]
      129596288 blocks [2/2] [UU]
      [=>...................]  resync =  8.4% (10884096/129596288) finish=14.5min speed=136124K/sec

md3 : active raid5 sdd1[3] sdc1[1] sda1[0]
      976510976 blocks super 1.2 level 5, 512k chunk, algorithm 2 [3/2] [UU_]
      [=>...................]  recovery =  5.2% (25508736/488255488) finish=156.2min speed=49297K/sec

md4 : inactive sde1[0](S)
      976630488 blocks super 1.2

unused devices: <none>
`

func TestParseMDStat(t *testing.T) {
	a := parseMDStat(mdstatSample)
	if len(a) != 4 {
		t.Fatalf("%+v", a)
	}
	if a[0].Name != "md1" || a[0].Level != "raid1" || a[0].Devices != 2 || a[0].Degraded != 0 || !a[0].Active || a[0].Action != "idle" || a[0].Progress != -1 {
		t.Errorf("md1 %+v", a[0])
	}
	if a[1].Action != "resync" || a[1].Progress != 8 || a[1].Degraded != 0 {
		t.Errorf("md2 %+v", a[1])
	}
	if a[2].Level != "raid5" || a[2].Devices != 3 || a[2].Degraded != 1 || a[2].Action != "recover" || a[2].Progress != 5 {
		t.Errorf("md3 %+v", a[2])
	}
	if a[3].Active {
		t.Errorf("md4 %+v", a[3])
	}
	if got := parseMDStat("Personalities :\nunused devices: <none>\n"); len(got) != 0 {
		t.Errorf("no arrays gave %+v", got)
	}
	// A computer with no software RAID has no RAID section.
	if readMDStat(t.TempDir()) != nil {
		t.Error("a root without /proc/mdstat gave a report")
	}
}

func TestTallyWHEA(t *testing.T) {
	at := time.Date(2026, 12, 1, 8, 0, 0, 0, time.UTC)
	rep := tallyWHEA([]wheaEvent{{ID: 19, Level: 3, At: at}, {ID: 18, Level: 2, At: at.Add(-time.Hour)}, {ID: 17, Level: 4, At: at.Add(-2 * time.Hour)}}, false)
	if *rep.Corrected.Value != 2 || *rep.Uncorrected.Value != 1 || rep.LatestID != 19 || !rep.LatestAt.Equal(at) || rep.WindowHours != 168 {
		t.Errorf("%+v", rep)
	}
	if rep := tallyWHEA(nil, false); *rep.Corrected.Value != 0 || *rep.Uncorrected.Value != 0 || rep.State != agentproto.FactRead || rep.LatestAt != nil {
		t.Errorf("none %+v", rep)
	}
	if rep := tallyWHEA(nil, true); rep.Detail == "" {
		t.Error("a truncated count did not say so")
	}
}

func TestParseWHEAEvent(t *testing.T) {
	// An event as EvtRender renders it (EvtRenderEventXml).
	x := `<Event xmlns='http://schemas.microsoft.com/win/2004/08/events/event'><System><Provider Name='Microsoft-Windows-WHEA-Logger' Guid='{c26c4f3c-3f66-4e99-8f7a-faaa7b7f1f6c}'/><EventID>19</EventID><Version>0</Version><Level>3</Level><Task>0</Task><TimeCreated SystemTime='2026-12-01T08:00:00.1234567Z'/><Channel>System</Channel></System><EventData/></Event>`
	e, err := parseWHEAEvent([]byte(x))
	if err != nil || e.ID != 19 || e.Level != 3 || e.At.Year() != 2026 {
		t.Errorf("%+v %v", e, err)
	}
	if _, err := parseWHEAEvent([]byte("<Event")); err == nil {
		t.Error("broken xml parsed")
	}
}

func TestSetSMBIOSStates(t *testing.T) {
	table, _ := os.ReadFile("testdata/vmware20-1-smbios-memory-board.bin")
	var rep agentproto.HardwareReport
	setSMBIOS(&rep, "vmware", table, nil)
	if rep.Memory.State != agentproto.FactRead || rep.Memory.Detail == "" {
		t.Errorf("a virtual machine's modules are the hypervisor's, and must say so: %+v", rep.Memory)
	}
	rep = agentproto.HardwareReport{}
	setSMBIOS(&rep, "", nil, os.ErrPermission)
	if rep.Memory.State != agentproto.FactUnavailable || rep.Memory.Reason != agentproto.ReasonNoSMBIOS || rep.Board.State != agentproto.FactUnavailable {
		t.Errorf("%+v %+v", rep.Memory, rep.Board)
	}
	rep = agentproto.HardwareReport{}
	setSMBIOS(&rep, "container", table, nil)
	if rep.Memory.Reason != agentproto.ReasonContainer || len(rep.Memory.Modules) != 0 {
		t.Errorf("%+v", rep.Memory)
	}
}

func TestExtrasLinuxStates(t *testing.T) {
	// A virtual machine: batteries, error counters and sensors are
	// unsupported with the reason, never healthy.
	var rep agentproto.HardwareReport
	extrasLinux(t.TempDir(), "kvm", &rep)
	if rep.Batteries.State != agentproto.FactUnsupported || rep.Batteries.Reason != agentproto.ReasonVirtualMachine ||
		rep.Errors.Memory.State != agentproto.FactUnsupported || rep.Sensors.State != agentproto.FactUnsupported {
		t.Errorf("vm: %+v %+v %+v", rep.Batteries, rep.Errors, rep.Sensors)
	}
	// A container: unavailable.
	rep = agentproto.HardwareReport{}
	extrasLinux(t.TempDir(), "container", &rep)
	if rep.Batteries.State != agentproto.FactUnavailable || rep.Sensors.Reason != agentproto.ReasonContainer || rep.RAID != nil {
		t.Errorf("container: %+v", rep)
	}
	// Physical, with nothing exposed: each says what it could not read.
	rep = agentproto.HardwareReport{}
	extrasLinux(t.TempDir(), "", &rep)
	if rep.Batteries.Reason != agentproto.ReasonNoBattery || rep.Errors.Memory.Reason != agentproto.ReasonNoEDAC ||
		rep.Sensors.Reason != agentproto.ReasonNoSensors || rep.Memory.Reason != agentproto.ReasonNoSMBIOS {
		t.Errorf("physical: %+v %+v %+v %+v", rep.Batteries, rep.Errors, rep.Sensors, rep.Memory)
	}
}

func TestReaderFillsExtras(t *testing.T) {
	called := ""
	r := &Reader{
		Inventory: inventory.Collector{Root: "/root"},
		sys: &platform{
			plan: func(string, inventory.ListedDisk) (*failure, target) { return nil, target{} },
			extras: func(root, virt string, rep *agentproto.HardwareReport) {
				called = root
				rep.Batteries = &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNoBattery}}
			},
		},
	}
	rep := r.Read(context.Background())
	if called != "/root" || rep.Batteries == nil || rep.Batteries.Reason != agentproto.ReasonNoBattery {
		t.Errorf("%q %+v", called, rep.Batteries)
	}
	// A panic in a reader leaves the sections nil and does not end the
	// agent.
	r.sys.extras = func(string, string, *agentproto.HardwareReport) { panic("boom") }
	if rep := r.Read(context.Background()); rep.Batteries != nil {
		t.Errorf("%+v", rep.Batteries)
	}
}
