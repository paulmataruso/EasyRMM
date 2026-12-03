package hardware

import (
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

func TestSMBIOSFieldsAreBoundsChecked(t *testing.T) {
	// A structure shorter than the offsets asked for reads as zero, not as a
	// panic: a short type 17 from an old BIOS.
	s := smbStruct{typ: 17, data: []byte{17, 5, 0, 0, 9}, strs: []string{"only"}}
	if s.u8(40) != 0 || s.u16(40) != 0 || s.u32(40) != 0 || s.str(40) != "" || s.u8(4) != 9 || s.u16(4) != 0 {
		t.Errorf("%+v", s)
	}
	if s.str(4) != "" {
		t.Errorf("string 9 of 1: %q", s.str(4))
	}
	// An extended size (0x7FFF) is in the 32-bit field at 0x1C, in megabytes.
	big := smbStruct{typ: 17, data: make([]byte, 0x20)}
	big.data[0x0c], big.data[0x0d] = 0xff, 0x7f
	big.data[0x1c], big.data[0x1d] = 0x00, 0x80 // 32768 MB
	if got := memorySizeMB(big); got != 32768 {
		t.Errorf("extended size %d", got)
	}
	// Speeds above 65,534 MT/s are in the extended field.
	fast := smbStruct{typ: 17, data: make([]byte, 0x60)}
	fast.data[0x15], fast.data[0x16] = 0xff, 0xff
	fast.data[0x54], fast.data[0x55] = 0x40, 0x1f // 8000
	if got := memorySpeed(fast, 0x15, 0x54); got != 8000 {
		t.Errorf("extended speed %d", got)
	}
}

func TestCleanSMB(t *testing.T) {
	for in, want := range map[string]string{
		"  Samsung  ": "Samsung", "To Be Filled By O.E.M.": "", "None": "", "Unknown": "", "": "",
		"Default string": "", strings.Repeat("x", 100): strings.Repeat("x", 64),
	} {
		if got := cleanSMB(in); got != want {
			t.Errorf("%q -> %q, want %q", in, got, want)
		}
	}
}

func TestShortError(t *testing.T) {
	if got := shortError(errors.New(strings.Repeat("e", 500))); len(got) != agentproto.MaxHardwareDetail {
		t.Errorf("%d", len(got))
	}
	if got := shortError(errors.New("short")); got != "short" {
		t.Errorf("%q", got)
	}
}

func TestReaderWithoutExtrasAndLog(t *testing.T) {
	// A platform with no extras leaves the sections nil; a panic with no log
	// set is still survived.
	r := &Reader{sys: &platform{}}
	var rep agentproto.HardwareReport
	r.readExtras("", &rep)
	if rep.Batteries != nil {
		t.Error("sections without extras")
	}
	r.sys.extras = func(string, string, *agentproto.HardwareReport) { panic("boom") }
	r.readExtras("", &rep)
}

func TestWindowsBatteryStatuses(t *testing.T) {
	info := batteryInformation{capabilities: batterySystem, chemistry: "PbAc", designed: 1000, full: 0xffffffff, cycles: 5}
	for state, want := range map[uint32]string{
		batteryDischarging:              agentproto.BatteryDischarging,
		batteryOnLine:                   agentproto.BatteryIdle,
		batteryOnLine | batteryCharging: agentproto.BatteryCharging,
		0:                               agentproto.BatteryUnknown,
	} {
		b := windowsBattery("battery0", info, &batteryStatusInfo{powerState: state, capacity: 500})
		if b.Status != want {
			t.Errorf("power state %x: %s, want %s", state, b.Status, want)
		}
		// A full-charge capacity that is not known gives neither a wear nor a
		// charge percentage.
		if b.FullCapacity.State != agentproto.FactUnknown || b.ChargePercent.State != agentproto.FactUnknown {
			t.Errorf("%+v", b)
		}
	}
	if b := windowsBattery("b", batteryInformation{designed: 100, full: 100}, &batteryStatusInfo{capacity: 500}); *b.ChargePercent.Value != 100 {
		t.Errorf("charge over full: %+v", b.ChargePercent)
	}
}

func TestPowerSupplyOddFiles(t *testing.T) {
	root := tree(t, map[string]string{
		"sys/class/power_supply/BAT0/type":               "Battery",
		"sys/class/power_supply/BAT0/status":             "Not charging",
		"sys/class/power_supply/BAT0/charge_full_design": "Not Available",
		"sys/class/power_supply/BAT0/charge_full":        "-5",
		"sys/class/power_supply/BAT0/cycle_count":        "n/a",
		"sys/class/power_supply/BAT0/capacity":           "150",
		"sys/class/power_supply/AC/type":                 "Mains",
		"sys/class/power_supply/AC/online":               "1",
		"sys/class/power_supply/AC2/type":                "Mains",
		"sys/class/power_supply/AC2/online":              "0",
		"sys/class/power_supply/usb/type":                "USB",
		"sys/class/power_supply/usb/online":              "1",
	})
	rep := readPowerSupply(root)
	b := rep.Batteries[0]
	if b.Status != agentproto.BatteryIdle || b.Unit != "" || b.DesignCapacity.State != agentproto.FactUnsupported ||
		b.FullCapacity.State != agentproto.FactUnknown || b.Cycles.State != agentproto.FactUnsupported ||
		b.ChargePercent.State != agentproto.FactUnknown {
		t.Errorf("%+v", b)
	}
	if rep.ACOnline == nil || !*rep.ACOnline {
		t.Errorf("AC %v", rep.ACOnline)
	}
	for in, want := range map[string]string{
		"Charging": agentproto.BatteryCharging, "Discharging": agentproto.BatteryDischarging, "Full": agentproto.BatteryFull,
		"Weird": agentproto.BatteryUnknown, "": agentproto.BatteryUnknown,
	} {
		if got := batteryStatus(in); got != want {
			t.Errorf("%q -> %s", in, got)
		}
	}
	// A read of a missing file, and a negative or absurd temperature.
	if f := milliCelsius(root + "/nope"); f.State != "" {
		t.Errorf("%+v", f)
	}
	hot := tree(t, map[string]string{"t": "200000"})
	if f := milliCelsius(hot + "/t"); f.State != agentproto.FactUnknown {
		t.Errorf("150 °C: %+v", f)
	}
}

func TestSensorOddFiles(t *testing.T) {
	root := tree(t, map[string]string{
		"sys/class/hwmon/hwmon0/name":        "it8728",
		"sys/class/hwmon/hwmon0/temp1_input": "Not Available",
		"sys/class/hwmon/hwmon0/temp2_input": "40000",
		"sys/class/hwmon/hwmon0/temp2_fault": "1",
		"sys/class/hwmon/hwmon0/fan1_input":  "garbled",
		"sys/class/hwmon/hwmon0/fan2_input":  "900",
	})
	rep := readSensors(root)
	by := map[string]agentproto.Sensor{}
	for _, s := range rep.Sensors {
		by[s.Name] = s
	}
	if by["temp1"].Value.State != agentproto.FactUnknown || !by["temp2"].Fault || by["fan1"].Value.State != agentproto.FactUnknown ||
		*by["fan2"].Value.Value != 900 {
		t.Errorf("%+v", by)
	}
	// Past MaxSensors, the rest are dropped.
	files := map[string]string{"sys/class/hwmon/hwmon0/name": "big"}
	for i := 1; i <= agentproto.MaxSensors+10; i++ {
		files["sys/class/hwmon/hwmon0/fan"+strings.Repeat("1", 1)+string(rune('a'+i%26))+"_input"] = "1"
	}
	if got := readSensors(tree(t, files)); len(got.Sensors) > agentproto.MaxSensors {
		t.Errorf("%d sensors", len(got.Sensors))
	}
}

func TestMDStatMore(t *testing.T) {
	// An array of the old kernels' format with a "(auto-read-only)" note, and
	// a progress line of a check.
	text := `Personalities : [raid1]
md0 : active (auto-read-only) raid1 sdb1[1] sda1[0]
      1046528 blocks super 1.2 [2/2] [UU]
      [=>...................]  check = 10.1% (1/10) finish=1.0min speed=1K/sec

`
	a := parseMDStat(text)
	if len(a) != 1 || !a[0].Active || a[0].Action != "check" || a[0].Progress != 10 || a[0].Level != "raid1" {
		t.Errorf("%+v", a)
	}
	root := tree(t, map[string]string{"proc/mdstat": text})
	if r := readMDStat(root); r == nil || r.State != agentproto.FactRead || len(r.Arrays) != 1 {
		t.Errorf("%+v", r)
	}
	// More arrays than MaxArrays are dropped.
	var b strings.Builder
	for i := 0; i < agentproto.MaxArrays+5; i++ {
		b.WriteString("md" + strings.Repeat("1", i%9+1) + string(rune('0'+i%10)) + " : active raid1 sda[0]\n      10 blocks [1/1] [U]\n\n")
	}
	if got := parseMDStat(b.String()); len(got) != agentproto.MaxArrays {
		t.Errorf("%d arrays", len(got))
	}
}

func TestParseSMBIOSLimitsAndGaps(t *testing.T) {
	// A system with no memory array record, a slot without a locator, and
	// more modules than MaxModules.
	var table []byte
	for i := 0; i < agentproto.MaxModules+3; i++ {
		table = append(table, memDevice(1024, 0x09, 0x1a, 1600, 1600, "", "", "")...)
	}
	mem, board := parseSMBIOS(table)
	if mem == nil || board != nil || len(mem.Modules) != agentproto.MaxModules || mem.ECC != "" || !strings.HasPrefix(mem.Modules[0].Slot, "slot ") {
		t.Fatalf("%+v %+v", mem, board)
	}
}

func TestSetSMBIOSWithoutBoardRecord(t *testing.T) {
	var table []byte
	table = append(table, memDevice(2048, 0x09, 0x1a, 0, 0, "A1", "", "")...)
	table = append(table, smbios(127, nil)...)
	var rep agentproto.HardwareReport
	setSMBIOS(&rep, "", table, nil)
	if rep.Memory.State != agentproto.FactRead || rep.Board.State != agentproto.FactUnsupported || rep.Board.Reason != agentproto.ReasonNotKept {
		t.Errorf("%+v %+v", rep.Memory, rep.Board)
	}
	// An empty table with no error is unavailable, with no detail.
	rep = agentproto.HardwareReport{}
	setSMBIOS(&rep, "", nil, nil)
	if rep.Memory.Reason != agentproto.ReasonNoSMBIOS || rep.Memory.Detail != "" {
		t.Errorf("%+v", rep.Memory)
	}
}
