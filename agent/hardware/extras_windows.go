//go:build windows

package hardware

import (
	"errors"
	"fmt"
	"unsafe"

	"golang.org/x/sys/windows"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// extrasWindows reads the sections beyond disks: SMBIOS from the firmware
// table, batteries through the battery class driver's IOCTLs, and the WHEA
// events of the System log through the event log API. No WMI, no PowerShell
// and no driver of EasyRMM's.
func extrasWindows(_, virtualization string, rep *agentproto.HardwareReport) {
	table, err := firmwareTable()
	setSMBIOS(rep, virtualization, table, err)
	setPower(rep, virtualization, table, err)

	// Temperatures: Windows exposes processor temperatures only through
	// vendor drivers or undocumented counters; the ADR (slice 5) reads no
	// kernel driver. Said once, in the section's reason.
	if sec, no := notHere(virtualization); no {
		rep.Batteries = &agentproto.BatteryReport{Section: sec}
		rep.Errors = &agentproto.ErrorReport{Memory: sec, WHEA: &agentproto.WHEAReport{Section: sec}}
		rep.Sensors = &agentproto.SensorReport{Section: sec}
		rep.Controller = &agentproto.ControllerReport{Section: sec}
		return
	}
	rep.Batteries = readBatteriesWindows()
	rep.Errors = &agentproto.ErrorReport{
		// Windows has no per-module error counters an agent can read; what it
		// keeps is the WHEA events, below.
		Memory: agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNotExposed,
			Detail: "Windows keeps no memory error counters; hardware error events are counted below."},
		WHEA: readWHEA(),
	}
	// The memory test's newest result, if the computer ever ran it (memtest.go).
	rep.MemTest = readMemTest()
	// The GPU's temperature is the one documented source (gpu.go).
	gpus, _ := readGPUs()
	rep.Sensors = windowsSensors(gpus)
	// Windows' IPMI interface is a WMI provider, which EasyRMM does not use
	// (ADR-0065: a second exception to the no-WMI rule is for the owner to
	// decide). SMBIOS still says whether a Redfish host interface exists.
	rep.Controller = controllerFromSMBIOS(virtualization, table, agentproto.Section{State: agentproto.FactUnavailable, Reason: agentproto.ReasonNoIPMI,
		Detail: "Windows' IPMI interface is reachable only through WMI, which EasyRMM does not use."})
}

var procGetSystemFirmwareTable = kernel32.NewProc("GetSystemFirmwareTable")

// rsmb is the firmware table provider 'RSMB', the raw SMBIOS table.
const rsmb = 0x52534D42

// firmwareTable returns the SMBIOS structure table: GetSystemFirmwareTable's
// RawSMBIOSData is 8 bytes (calling method, version, DMI revision, length)
// and then the table.
func firmwareTable() ([]byte, error) {
	n, _, e := procGetSystemFirmwareTable.Call(rsmb, 0, 0, 0)
	if n == 0 {
		return nil, fmt.Errorf("GetSystemFirmwareTable: %w", e)
	}
	buf := make([]byte, n)
	got, _, e := procGetSystemFirmwareTable.Call(rsmb, 0, uintptr(unsafe.Pointer(&buf[0])), n)
	if got == 0 || got > n {
		return nil, fmt.Errorf("GetSystemFirmwareTable: %w", e)
	}
	buf = buf[:got]
	if len(buf) < 8 {
		return nil, errors.New("the SMBIOS table is too short")
	}
	return buf[8:], nil
}

// readBatteriesWindows enumerates the battery class's device interfaces and
// asks each for its information and status. No battery is unsupported.
func readBatteriesWindows() *agentproto.BatteryReport {
	paths, err := batteryPaths()
	if err != nil {
		return &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactUnknown, Reason: agentproto.ReasonIOError, Detail: shortError(err)}}
	}
	rep := &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactRead}}
	var ac *bool
	for i, p := range paths {
		if len(rep.Batteries) == agentproto.MaxBatteries {
			break
		}
		b, err := readBattery(p, fmt.Sprintf("battery%d", i))
		if err != nil {
			continue
		}
		rep.Batteries = append(rep.Batteries, b)
		if b.Status == agentproto.BatteryDischarging {
			v := false
			ac = &v
		} else if ac == nil && (b.Status == agentproto.BatteryCharging || b.Status == agentproto.BatteryIdle || b.Status == agentproto.BatteryFull) {
			v := true
			ac = &v
		}
	}
	rep.ACOnline = ac
	if len(rep.Batteries) == 0 {
		return &agentproto.BatteryReport{Section: agentproto.Section{State: agentproto.FactUnsupported, Reason: agentproto.ReasonNoBattery}}
	}
	return rep
}

var (
	setupapi                          = windows.NewLazySystemDLL("setupapi.dll")
	procSetupDiGetClassDevs           = setupapi.NewProc("SetupDiGetClassDevsW")
	procSetupDiEnumDeviceInterfaces   = setupapi.NewProc("SetupDiEnumDeviceInterfaces")
	procSetupDiGetDeviceInterfaceData = setupapi.NewProc("SetupDiGetDeviceInterfaceDetailW")
	procSetupDiDestroyDeviceInfoList  = setupapi.NewProc("SetupDiDestroyDeviceInfoList")
)

// guidDevClassBattery is GUID_DEVCLASS_BATTERY, whose device interfaces the
// battery class driver publishes.
var guidDevClassBattery = windows.GUID{Data1: 0x72631e54, Data2: 0x78a4, Data3: 0x11d0, Data4: [8]byte{0xbc, 0xf7, 0x00, 0xaa, 0x00, 0xb7, 0xb3, 0x2a}}

const (
	digcfPresent         = 0x2
	digcfDeviceInterface = 0x10
)

// spDeviceInterfaceData is SP_DEVICE_INTERFACE_DATA.
type spDeviceInterfaceData struct {
	cbSize      uint32
	classGUID   windows.GUID
	flags       uint32
	reservedPtr uintptr
}

func batteryPaths() ([]string, error) {
	set, _, e := procSetupDiGetClassDevs.Call(uintptr(unsafe.Pointer(&guidDevClassBattery)), 0, 0, digcfPresent|digcfDeviceInterface)
	if windows.Handle(set) == windows.InvalidHandle {
		return nil, fmt.Errorf("SetupDiGetClassDevs: %w", e)
	}
	defer func() { _, _, _ = procSetupDiDestroyDeviceInfoList.Call(set) }()
	var paths []string
	for i := 0; i < 32; i++ {
		var d spDeviceInterfaceData
		d.cbSize = uint32(unsafe.Sizeof(d))
		ok, _, _ := procSetupDiEnumDeviceInterfaces.Call(set, 0, uintptr(unsafe.Pointer(&guidDevClassBattery)), uintptr(i), uintptr(unsafe.Pointer(&d)))
		if ok == 0 {
			break // ERROR_NO_MORE_ITEMS: the list is done
		}
		var need uint32
		_, _, _ = procSetupDiGetDeviceInterfaceData.Call(set, uintptr(unsafe.Pointer(&d)), 0, 0, uintptr(unsafe.Pointer(&need)), 0) // asks only for the size
		if need < 6 || need > 4096 {
			continue
		}
		buf := make([]byte, need)
		// SP_DEVICE_INTERFACE_DETAIL_DATA_W's cbSize is the size of its fixed
		// part: 8 on 64-bit Windows, 6 on 32-bit.
		cb := uint32(8)
		if unsafe.Sizeof(uintptr(0)) == 4 {
			cb = 6
		}
		*(*uint32)(unsafe.Pointer(&buf[0])) = cb
		ok, _, _ = procSetupDiGetDeviceInterfaceData.Call(set, uintptr(unsafe.Pointer(&d)), uintptr(unsafe.Pointer(&buf[0])), uintptr(need), 0, 0)
		if ok == 0 {
			continue
		}
		paths = append(paths, windows.UTF16PtrToString((*uint16)(unsafe.Pointer(&buf[4]))))
	}
	return paths, nil
}

// Battery IOCTLs (batclass.h): CTL_CODE(FILE_DEVICE_BATTERY = 0x29, function,
// METHOD_BUFFERED, FILE_READ_ACCESS).
const (
	ioctlBatteryQueryTag         = 0x294040
	ioctlBatteryQueryInformation = 0x294044
	ioctlBatteryQueryStatus      = 0x29404C
	// batteryInformationLevel is BatteryInformation in
	// BATTERY_QUERY_INFORMATION_LEVEL; 4 and 6 are the device and
	// manufacturer names.
	batteryInformationLevel = 0
	batteryDeviceName       = 4
	batteryManufactureName  = 6
)

func ioctl(h windows.Handle, code uint32, in []byte, out []byte) (int, error) {
	var ip, op *byte
	if len(in) > 0 {
		ip = &in[0]
	}
	if len(out) > 0 {
		op = &out[0]
	}
	var n uint32
	err := windows.DeviceIoControl(h, code, ip, uint32(len(in)), op, uint32(len(out)), &n, nil) //nolint:gosec // the buffers are a few bytes
	return int(n), err
}

func le32(v uint32) []byte { return []byte{byte(v), byte(v >> 8), byte(v >> 16), byte(v >> 24)} } //nolint:gosec // the low byte of each shift

// readBattery asks one battery for its information and status.
func readBattery(path, name string) (agentproto.Battery, error) {
	p, err := windows.UTF16PtrFromString(path)
	if err != nil {
		return agentproto.Battery{}, err
	}
	h, err := windows.CreateFile(p, windows.GENERIC_READ|windows.GENERIC_WRITE, windows.FILE_SHARE_READ|windows.FILE_SHARE_WRITE, nil, windows.OPEN_EXISTING, 0, 0)
	if err != nil {
		return agentproto.Battery{}, err
	}
	defer func() { _ = windows.CloseHandle(h) }()
	tagBuf := make([]byte, 4)
	if _, err := ioctl(h, ioctlBatteryQueryTag, le32(0), tagBuf); err != nil {
		return agentproto.Battery{}, err
	}
	tag := uint32(tagBuf[0]) | uint32(tagBuf[1])<<8 | uint32(tagBuf[2])<<16 | uint32(tagBuf[3])<<24
	if tag == 0 {
		return agentproto.Battery{}, errors.New("no battery in the slot")
	}
	query := func(level uint32, size int) ([]byte, error) {
		// BATTERY_QUERY_INFORMATION: BatteryTag, InformationLevel, AtRate.
		in := append(append(le32(tag), le32(level)...), le32(0)...)
		out := make([]byte, size)
		n, err := ioctl(h, ioctlBatteryQueryInformation, in, out)
		return out[:n], err
	}
	raw, err := query(batteryInformationLevel, batteryInformationSize)
	if err != nil {
		return agentproto.Battery{}, err
	}
	info, err := parseBatteryInformation(raw)
	if err != nil {
		return agentproto.Battery{}, err
	}
	var st *batteryStatusInfo
	// BATTERY_WAIT_STATUS: BatteryTag, Timeout 0, PowerState, LowCapacity,
	// HighCapacity.
	in := append(append(append(append(le32(tag), le32(0)...), le32(0)...), le32(0)...), le32(0)...)
	out := make([]byte, batteryStatusSize)
	if n, err := ioctl(h, ioctlBatteryQueryStatus, in, out); err == nil {
		if s, err := parseBatteryStatus(out[:n]); err == nil {
			st = &s
		}
	}
	b := windowsBattery(name, info, st)
	b.Manufacturer = cleanSMB(utf16Text(query(batteryManufactureName, 128)))
	b.Model = cleanSMB(utf16Text(query(batteryDeviceName, 128)))
	return b, nil
}

// utf16Text reads a name an information query returned, in UTF-16.
func utf16Text(b []byte, err error) string {
	if err != nil || len(b) < 2 {
		return ""
	}
	u := make([]uint16, len(b)/2)
	for i := range u {
		u[i] = uint16(b[2*i]) | uint16(b[2*i+1])<<8
	}
	return windows.UTF16ToString(u)
}
