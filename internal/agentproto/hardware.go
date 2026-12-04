package agentproto

import "time"

// Hardware health (ADR-0065). The agent reads each disk's health every 30
// minutes and sends what it read, fact by fact, in a report of its own: not
// in the heartbeat, which stays small, and not in the hashed inventory,
// whose hash would change every half hour. The agent judges nothing; the
// server applies one table of rules to what it reads.
const (
	// PathHardware receives a device's hardware report. A server without
	// it answers 404, and the agent drops that reading.
	PathHardware = "/api/agent/v1/hardware"
	// MaxHardwareBody is the largest hardware report the server reads: at
	// most MaxListed disks of about 3 KiB each, and 267 KiB when every one
	// has every fact and its attribute table at their longest (ADR-0065,
	// Size, as amended).
	MaxHardwareBody = 512 << 10
	// MaxAttributes is the most ATA SMART attributes a disk lists: the
	// attribute table has 30 entries.
	MaxAttributes = 30
	// MaxHardwareDetail bounds a disk's detail, such as a Windows error
	// number.
	MaxHardwareDetail = 200
)

// States of a fact, or of a disk as a whole, as the agent reports them. The
// agent never says healthy or failing: the server judges what was read.
const (
	// FactRead: read, with its value.
	FactRead = "read"
	// FactUnknown: EasyRMM could read it here, and this time it could not
	// tell (a timeout, an I/O error, a bad checksum, a sleeping disk).
	FactUnknown = "unknown"
	// FactUnsupported: the disk, by what it is, has no such data (a virtual
	// disk, an SD card, an attribute the drive does not keep).
	FactUnsupported = "unsupported"
	// FactUnavailable: the data exists, but EasyRMM cannot reach it from
	// where the agent runs (behind a RAID controller, a driver that
	// refuses, a USB bridge, a container).
	FactUnavailable = "unavailable"
)

// Reasons the agent gives for a disk or a fact that was not read, or the
// server for what it shows. Each is a fixed code the console puts in words;
// the server makes any other code unknown (ReasonInvalidReport).
const (
	// The agent runs in a container (unavailable).
	ReasonContainer = "container"
	// A hypervisor's emulated disk (unsupported).
	ReasonVirtualDisk = "virtual_disk"
	// A read failed on a machine the inventory names as virtual
	// (unsupported).
	ReasonVirtualMachine = "virtual_machine"
	// A Storage Spaces virtual disk (unsupported).
	ReasonStorageSpaces = "storage_spaces"
	// An SD or MMC card (unsupported).
	ReasonMemoryCard = "memory_card"
	// A logical volume of a hardware RAID controller (unavailable).
	ReasonRAIDController = "raid_controller"
	// A storage driver on the way refused the query (unavailable).
	ReasonStorageDriver = "storage_driver"
	// The device itself refused the query as not supported (unsupported).
	ReasonDeviceRefused = "device_refused"
	// SAS, FC, iSCSI or another SCSI disk: its own health pages
	// are not read yet (unavailable).
	ReasonProtocolNotRead = "protocol_not_read"
	// A disk behind a USB bridge: not read until a later slice
	// (unavailable).
	ReasonUSBBridge = "usb_bridge"
	// The drive has no SMART feature set (unsupported).
	ReasonNoSMART = "no_smart"
	// SMART is turned off on the drive (unavailable).
	ReasonSMARTOff = "smart_off"
	// The disk is in standby and was not woken (unknown).
	ReasonAsleep = "asleep"
	// The disk did not answer within the kernel's or the port driver's
	// timeout (unknown).
	ReasonTimeout = "timeout"
	// The disk timed out within the last 24 hours and is left alone until
	// then (unknown).
	ReasonTimedOutRecently = "timed_out_recently"
	// The query failed with an I/O error (unknown).
	ReasonIOError = "io_error"
	// The agent may not send the query, as without CAP_SYS_ADMIN
	// (unavailable).
	ReasonAccessDenied = "access_denied"
	// The answer's checksum is wrong (unknown).
	ReasonBadChecksum = "bad_checksum"
	// The answer is too short or malformed (unknown).
	ReasonBadAnswer = "bad_answer"
	// The agent failed reading it: a panic in a parser (unknown).
	ReasonAgentError = "agent_error"
	// The drive that answered gives a serial number other than the one the
	// inventory lists for the disk: its name now leads to another disk
	// (unknown).
	ReasonOtherDisk = "other_disk"
	// The drive does not keep this fact (unsupported).
	ReasonNotKept = "not_kept"
	// The drive keeps this statistic but holds no valid value for it now
	// (unknown).
	ReasonNotValid = "not_valid"
	// The operating system does not expose the fact without a query the
	// inventory does not send (unavailable).
	ReasonNotExposed = "not_exposed"
	// Neither the drive's verdict nor its attributes against their
	// thresholds could be read (unknown).
	ReasonNoVerdict = "no_verdict"
	// There is no battery (unsupported).
	ReasonNoBattery = "no_battery"
	// The kernel has no memory error counters: no ECC memory, or no EDAC
	// driver for it (unavailable).
	ReasonNoEDAC = "no_edac"
	// The reading needs a kernel driver EasyRMM does not install
	// (unavailable).
	ReasonNoDriver = "no_driver"
	// The system exposes no sensors of this kind (unavailable).
	ReasonNoSensors = "no_sensors"
	// The computer has no management controller EasyRMM can talk to from
	// inside: no IPMI device (unavailable).
	ReasonNoIPMI = "no_ipmi"
	// The management controller offers Redfish over its host interface,
	// which needs credentials EasyRMM does not have (unavailable).
	ReasonNeedsCredentials = "needs_credentials" //nolint:gosec // a reason code, not a credential
	// SMBIOS could not be read (unavailable).
	ReasonNoSMBIOS = "no_smbios"
	// The drive keeps no self-test log, or none has run (unsupported).
	ReasonNoSelfTest = "no_self_test"
	// Set by the server: a healthy disk not read for over 2 hours
	// (unknown).
	ReasonStale = "stale"
	// Set by the server: the device's latest report does not list the
	// disk (unknown).
	ReasonMissing = "missing"
	// Set by the server: a state or reason it does not know, or a value
	// out of bounds (unknown).
	ReasonInvalidReport = "invalid_report"
)

// reasons are every reason KnownReason accepts.
var reasons = map[string]bool{
	ReasonContainer: true, ReasonVirtualDisk: true, ReasonVirtualMachine: true, ReasonStorageSpaces: true,
	ReasonMemoryCard: true, ReasonRAIDController: true, ReasonStorageDriver: true, ReasonDeviceRefused: true,
	ReasonProtocolNotRead: true, ReasonUSBBridge: true, ReasonNoSMART: true, ReasonSMARTOff: true,
	ReasonAsleep: true, ReasonTimeout: true, ReasonTimedOutRecently: true, ReasonIOError: true,
	ReasonAccessDenied: true, ReasonBadChecksum: true, ReasonBadAnswer: true, ReasonAgentError: true, ReasonOtherDisk: true,
	ReasonNotKept: true, ReasonNotValid: true, ReasonNotExposed: true, ReasonNoVerdict: true,
	ReasonNoBattery: true, ReasonNoEDAC: true, ReasonNoDriver: true, ReasonNoSensors: true, ReasonNoSMBIOS: true,
	ReasonNoIPMI: true, ReasonNeedsCredentials: true, ReasonNoSelfTest: true, ReasonNoRAIDTool: true,
	ReasonStale: true, ReasonMissing: true, ReasonInvalidReport: true,
}

// KnownReason reports whether code is one of the Reason* codes.
func KnownReason(code string) bool { return reasons[code] }

// Fact is one numeric fact with its state. Value is set only when State is
// FactRead; Reason only when it is not.
type Fact struct {
	State  string `json:"state"`
	Reason string `json:"reason,omitempty"`
	Value  *int64 `json:"value,omitempty"`
}

// TextFact is Fact for text, such as a disk's firmware revision.
type TextFact struct {
	State  string `json:"state"`
	Reason string `json:"reason,omitempty"`
	Value  string `json:"value,omitempty"`
}

// Read is a fact read with value v.
func Read(v int64) Fact { return Fact{State: FactRead, Value: &v} }

// NotRead is a fact in state (unknown, unsupported or unavailable) for
// reason.
func NotRead(state, reason string) Fact { return Fact{State: state, Reason: reason} }

// HardwareReport is what the agent read from the device's hardware at one
// reading: the disks (slice 1), then the rest of what ADR-0065's slices 2 to
// 5 and the software RAID part of slice 8 name. A section the agent did not
// read at all (an older agent, a platform with nothing to read) is nil; a
// section it tried carries its state, so that a virtual machine says
// unsupported and a missing driver says unavailable, never healthy.
type HardwareReport struct {
	Disks []DiskHealth `json:"disks"`
	// Memory: the memory modules and the ECC setting, from SMBIOS (slice 2).
	Memory *MemoryInfo `json:"memory,omitempty"`
	// Board: the motherboard, from SMBIOS (slice 2).
	Board *BoardInfo `json:"board,omitempty"`
	// Batteries: capacity, wear and cycles (slice 3).
	Batteries *BatteryReport `json:"batteries,omitempty"`
	// Errors: memory error counters and Windows hardware error events
	// (slice 4).
	Errors *ErrorReport `json:"errors,omitempty"`
	// Sensors: temperatures, fans and throttle counters (slice 5).
	Sensors *SensorReport `json:"sensors,omitempty"`
	// RAID: Linux software RAID arrays (slice 8, the part that needs no
	// controller tool).
	RAID *RAIDReport `json:"raid,omitempty"`
	// MemTest: the newest result of the Windows Memory Diagnostic, on Windows,
	// when the computer has run it (slice 7). nil otherwise.
	MemTest *MemTestReport `json:"memTest,omitempty"`
	// HardwareRAID: hardware RAID controllers, through the maker's tool where
	// an operator installed it (slice 8, hwraid.go).
	HardwareRAID *HardwareRAIDReport `json:"hardwareRaid,omitempty"`
	// Power: the power supplies, from SMBIOS and, on a server with an IPMI
	// device, its sensors (slice 8).
	Power *PowerReport `json:"power,omitempty"`
	// Controller: the management controller (BMC), as far as it can be
	// reached from inside the computer without credentials (slice 8).
	Controller *ControllerReport `json:"controller,omitempty"`
}

// Limits on the lists of the sections above, which the server holds to as
// well.
const (
	MaxModules   = 64
	MaxBatteries = 8
	MaxCounters  = 128
	MaxSensors   = 96
	MaxArrays    = 32
	MaxSupplies  = 16
)

// Section says whether one kind of hardware was read as a whole. State is
// FactRead when it was; otherwise Reason says why not.
type Section struct {
	State  string `json:"state"`
	Reason string `json:"reason,omitempty"`
	// Detail is a short detail for people, at most MaxHardwareDetail
	// characters.
	Detail string `json:"detail,omitempty"`
}

// MemoryInfo is what SMBIOS says of the memory: its modules, the ECC setting
// of the memory array and its slots. None of it is judged.
type MemoryInfo struct {
	Section
	// ECC is the memory array's error correction in words ("none",
	// "single-bit ECC"), empty when SMBIOS does not say.
	ECC string `json:"ecc,omitempty"`
	// Slots is the number of memory slots, with EmptySlots of them empty.
	Slots      int            `json:"slots,omitempty"`
	EmptySlots int            `json:"emptySlots,omitempty"`
	Modules    []MemoryModule `json:"modules,omitempty"`
}

// MemoryModule is one populated memory slot, from SMBIOS type 17.
type MemoryModule struct {
	Slot string `json:"slot"`
	// SizeMB is the module's size; 0 when SMBIOS does not say.
	SizeMB int64 `json:"sizeMb"`
	// SpeedMTs and ConfiguredSpeedMTs are in megatransfers a second; 0 when
	// SMBIOS does not say.
	SpeedMTs           int    `json:"speedMts,omitempty"`
	ConfiguredSpeedMTs int    `json:"configuredSpeedMts,omitempty"`
	Type               string `json:"type,omitempty"`
	FormFactor         string `json:"formFactor,omitempty"`
	Manufacturer       string `json:"manufacturer,omitempty"`
	PartNumber         string `json:"partNumber,omitempty"`
}

// BoardInfo is the motherboard, from SMBIOS type 2.
type BoardInfo struct {
	Section
	Manufacturer string `json:"manufacturer,omitempty"`
	Product      string `json:"product,omitempty"`
	Version      string `json:"version,omitempty"`
}

// Battery charging states (Battery.Status).
const (
	BatteryCharging    = "charging"
	BatteryDischarging = "discharging"
	BatteryFull        = "full"
	BatteryIdle        = "idle"
	BatteryUnknown     = "unknown"
)

// Capacity units of a battery (Battery.Unit).
const (
	UnitMWh = "mWh"
	UnitMAh = "mAh"
)

// BatteryReport is the device's batteries. State is unsupported
// (ReasonNoBattery) on a machine with none, and for a virtual machine.
type BatteryReport struct {
	Section
	// ACOnline says whether mains power is connected, nil when not known.
	ACOnline  *bool     `json:"acOnline,omitempty"`
	Batteries []Battery `json:"batteries,omitempty"`
}

// Battery is one battery. Capacities are in Unit; wear is made from them by
// the server.
type Battery struct {
	// Name is the system's: BAT0, or battery0 on Windows.
	Name         string `json:"name"`
	Manufacturer string `json:"manufacturer,omitempty"`
	Model        string `json:"model,omitempty"`
	Chemistry    string `json:"chemistry,omitempty"`
	Unit         string `json:"unit,omitempty"`
	// DesignCapacity and FullCapacity: what the battery was made to hold
	// and what it holds fully charged now.
	DesignCapacity Fact `json:"designCapacity"`
	FullCapacity   Fact `json:"fullCapacity"`
	// Cycles is the charge cycle count; unsupported where the system does
	// not count (Windows reports 0 for that).
	Cycles Fact `json:"cycles"`
	// ChargePercent is the present charge, 0 to 100.
	ChargePercent Fact   `json:"chargePercent"`
	Status        string `json:"status,omitempty"`
}

// ErrorReport is the hardware error counters: the memory controllers'
// (Linux EDAC) and Windows' WHEA events.
type ErrorReport struct {
	// Memory says whether memory error counters were read; its counters
	// are in Counters.
	Memory   Section        `json:"memory"`
	Counters []ErrorCounter `json:"counters,omitempty"`
	// WHEA is Windows' hardware error events; nil on other systems.
	WHEA *WHEAReport `json:"whea,omitempty"`
}

// ErrorCounter is one memory controller's or DIMM's error counts since the
// computer started.
type ErrorCounter struct {
	// Source is the kernel's name (mc0, mc0/dimm1); Label is the DIMM's
	// own label where it has one.
	Source string `json:"source"`
	Label  string `json:"label,omitempty"`
	// Corrected and Uncorrected are error counts.
	Corrected   Fact `json:"corrected"`
	Uncorrected Fact `json:"uncorrected"`
}

// WHEAReport counts the Windows Hardware Error Architecture events of the
// System log in the last WindowHours. Corrected ones are events of level
// Warning or Information, uncorrected ones of level Error or Critical.
type WHEAReport struct {
	Section
	WindowHours int  `json:"windowHours,omitempty"`
	Corrected   Fact `json:"corrected,omitzero"`
	Uncorrected Fact `json:"uncorrected,omitzero"`
	// LatestAt and LatestID are the newest event's time and event ID.
	LatestAt *time.Time `json:"latestAt,omitempty"`
	LatestID int        `json:"latestId,omitempty"`
}

// Sensor kinds (Sensor.Kind).
const (
	SensorTemperature = "temperature"
	SensorFan         = "fan"
	// SensorThrottle counts the times the processor slowed down for heat.
	SensorThrottle = "throttle"
)

// SensorReport is the temperatures, fans and throttle counters the system
// exposes. Where it exposes none, State and Reason say why.
type SensorReport struct {
	Section
	Sensors []Sensor `json:"sensors,omitempty"`
}

// Sensor is one reading: °C for a temperature, RPM for a fan, a count for a
// throttle counter.
type Sensor struct {
	Kind string `json:"kind"`
	// Chip is the device that has it (coretemp, nct6775); Name is its own
	// name or label.
	Chip  string `json:"chip,omitempty"`
	Name  string `json:"name"`
	Value Fact   `json:"value"`
	// High and Critical are a temperature's own limits in °C.
	High     Fact `json:"high,omitzero"`
	Critical Fact `json:"critical,omitzero"`
	// Fault: the chip says the sensor or fan is faulty.
	Fault bool `json:"fault,omitempty"`
}

// RAIDReport is the software RAID arrays of the computer (Linux md). A
// hardware controller's arrays show only as ReasonRAIDController on its
// disks.
type RAIDReport struct {
	Section
	Arrays []RAIDArray `json:"arrays,omitempty"`
}

// RAIDArray is one md array. Degraded is how many members are missing.
type RAIDArray struct {
	Name     string `json:"name"`
	Level    string `json:"level,omitempty"`
	Devices  int    `json:"devices"`
	Degraded int    `json:"degraded"`
	// Active is false for an inactive array.
	Active bool `json:"active"`
	// Action is what the array is doing: idle, resync, recover, check,
	// repair, reshape; empty when unknown.
	Action string `json:"action,omitempty"`
	// Progress is the percentage done of Action, -1 when none.
	Progress int `json:"progress"`
}

// Power supply sources (PowerSupply.Source).
const (
	// SourceSMBIOS: the firmware's table (type 39), whose status is the
	// firmware's own and need not change while the computer runs.
	SourceSMBIOS = "smbios"
	// SourceIPMI: a sensor of the management controller, read now.
	SourceIPMI = "ipmi"
)

// Power supply statuses (PowerSupply.Status), as the source says them.
const (
	SupplyOK         = "ok"
	SupplyNonCrit    = "non_critical"
	SupplyCritical   = "critical"
	SupplyUnknown    = "unknown"
	SupplyNotPresent = "not_present"
)

// PowerReport is the computer's power supplies. A computer that lists none
// says why in State and Reason (a virtual machine: unsupported).
type PowerReport struct {
	Section
	Supplies []PowerSupply `json:"supplies,omitempty"`
}

// PowerSupply is one power supply. Serial numbers are never sent.
type PowerSupply struct {
	// Name is its location (PSU 1, Bay 2) or the sensor's name.
	Name         string `json:"name"`
	Source       string `json:"source"`
	Manufacturer string `json:"manufacturer,omitempty"`
	Model        string `json:"model,omitempty"`
	// MaxWatts is the rated power, 0 when not known.
	MaxWatts int    `json:"maxWatts,omitempty"`
	Status   string `json:"status"`
	// Unplugged: the supply says it is not connected to mains power.
	Unplugged bool `json:"unplugged,omitempty"`
	// Detail says in words what an IPMI sensor reports ("input lost").
	Detail string `json:"detail,omitempty"`
}

// ControllerReport is what is known of the computer's management controller
// (BMC) from inside it.
type ControllerReport struct {
	Section
	// IPMI: the kernel's IPMI device answered (Linux).
	IPMI bool `json:"ipmi,omitempty"`
	// Firmware is the controller's firmware revision, as "2.10".
	Firmware string `json:"firmware,omitempty"`
	// Vendor is the IANA enterprise number's name, when it is one EasyRMM
	// knows.
	Vendor string `json:"vendor,omitempty"`
	// RedfishHostInterface: SMBIOS lists a Redfish host interface (type
	// 42), which needs credentials EasyRMM does not have.
	RedfishHostInterface bool `json:"redfishHostInterface,omitempty"`
}

// Disk protocols.
const (
	ProtocolNVMe = "nvme"
	ProtocolATA  = "ata"
)

// SMART status values (DiskHealth.SMARTStatus): what SMART RETURN STATUS
// answered.
const (
	SMARTPassed            = 0 // LBA mid and high 4Fh and C2h
	SMARTThresholdExceeded = 1 // F4h and 2Ch
)

// DiskHealth is one disk's reading. Name, Model and Serial are the
// inventory's for the same disk, so that the server can match the report
// with the inventory. When State is not FactRead the disk as a whole was not
// read, Reason says why, and the facts are left out.
type DiskHealth struct {
	// Name is the inventory's: sda, nvme0n1, PhysicalDrive1.
	Name   string `json:"name"`
	Model  string `json:"model"`
	Serial string `json:"serial"`
	// State is FactRead when the disk was read (its facts then say what
	// was), else why not.
	State  string `json:"state"`
	Reason string `json:"reason,omitempty"`
	// Detail is a short detail for people, such as a driver's error
	// number; at most MaxHardwareDetail characters.
	Detail string `json:"detail,omitempty"`
	// Protocol is ProtocolNVMe or ProtocolATA once the disk answered.
	Protocol string `json:"protocol,omitempty"`
	// Route is how the disk answered: on Windows "device" or "adapter" (the
	// NVMe protocol-specific property asked of the device or of its
	// adapter) or "ata" (ATA pass-through); on Linux "nvme" (the NVMe
	// admin ioctl) or "sg" (SG_IO with ATA PASS-THROUGH (16)).
	Route string `json:"route,omitempty"`
	// ReadAt is when the agent read the disk, by its own clock.
	ReadAt time.Time `json:"readAt"`

	// CriticalWarning is NVMe's critical warning byte, the drive's verdict.
	CriticalWarning Fact `json:"criticalWarning,omitzero"`
	// SMARTStatus is ATA SMART RETURN STATUS: SMARTPassed or
	// SMARTThresholdExceeded, the drive's verdict.
	SMARTStatus Fact `json:"smartStatus,omitzero"`
	// Thresholds says whether READ ATTRIBUTE THRESHOLDS was read; its
	// values are in Attributes. They give the verdict where SMARTStatus
	// could not be read.
	Thresholds Fact `json:"thresholds,omitzero"`
	// Temperature is the drive's own, in °C.
	Temperature Fact `json:"temperature,omitzero"`
	// TemperatureLimit is the drive's own warning temperature in °C: NVMe
	// WCTEMP, ATA Device Statistics' specified maximum.
	TemperatureLimit Fact `json:"temperatureLimit,omitzero"`
	// Wear is the percentage of rated endurance used, which may exceed 100
	// (NVMe: 255 means above 254).
	Wear Fact `json:"wear,omitzero"`
	// AvailableSpare and AvailableSpareThreshold are NVMe's, in percent.
	AvailableSpare          Fact `json:"availableSpare,omitzero"`
	AvailableSpareThreshold Fact `json:"availableSpareThreshold,omitzero"`
	// MediaErrors is NVMe's count of media and data integrity errors.
	MediaErrors Fact `json:"mediaErrors,omitzero"`
	// ReallocatedSectors is ATA attribute 5, or Device Statistics' count.
	ReallocatedSectors Fact `json:"reallocatedSectors,omitzero"`
	// PendingSectors is ATA attribute 197.
	PendingSectors Fact `json:"pendingSectors,omitzero"`
	// UncorrectableSectors is ATA attribute 198.
	UncorrectableSectors Fact `json:"uncorrectableSectors,omitzero"`
	// DriveErrors is NVMe's number of error information log entries, or
	// the ATA summary SMART error log's count.
	DriveErrors  Fact `json:"driveErrors,omitzero"`
	PowerOnHours Fact `json:"powerOnHours,omitzero"`
	// DataWritten is NVMe's data units written, each 1,000 units of 512
	// bytes.
	DataWritten     Fact `json:"dataWritten,omitzero"`
	UnsafeShutdowns Fact `json:"unsafeShutdowns,omitzero"`
	// PowerMode is ATA CHECK POWER MODE's answer: 00h standby, 80h idle,
	// FFh active or idle.
	PowerMode Fact `json:"powerMode,omitzero"`
	// SelfTest is the outcome of the latest self-test the drive's own log
	// shows as completed (a test aborted or still running is skipped):
	// SelfTestPassed or SelfTestFailed. A drive that keeps no log, or has
	// none run, is unsupported. Read from the drive's log, never started by
	// the reading (ADR-0065, slice 7).
	SelfTest Fact `json:"selfTest,omitzero"`
	// SelfTestHours is the drive's power-on hours when that test ended.
	SelfTestHours Fact `json:"selfTestHours,omitzero"`
	// Attributes is the ATA SMART attribute table, with each attribute's
	// threshold when Thresholds was read.
	Attributes []Attribute `json:"attributes,omitempty"`
}

// Values of DiskHealth.SelfTest.
const (
	SelfTestPassed int64 = 0
	SelfTestFailed int64 = 1
)

// Attribute is one entry of the ATA SMART attribute table. The meaning of
// Raw is the drive maker's, but for the few attributes whose meaning makers
// share.
type Attribute struct {
	ID uint8 `json:"id"`
	// Flags: bit 0 means pre-fail.
	Flags uint16 `json:"flags"`
	Value uint8  `json:"value"`
	Worst uint8  `json:"worst"`
	// Threshold is nil when the thresholds were not read.
	Threshold *uint8 `json:"threshold,omitempty"`
	// Raw is the attribute's 48-bit raw value.
	Raw uint64 `json:"raw"`
}

// PreFail reports whether the attribute is a pre-fail one.
func (a Attribute) PreFail() bool { return a.Flags&1 != 0 }

// MemTestReport is the result of the Windows Memory Diagnostic as the System
// log records it: Errors is true when the test found memory errors.
type MemTestReport struct {
	Errors bool       `json:"errors"`
	At     *time.Time `json:"at,omitempty"`
}
