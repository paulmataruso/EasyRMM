package agentproto

import "time"

// What a BMC reader agent read from a management controller over Redfish
// (ADR-0098). The controller is not the computer the agent runs on: the report
// is about the controller's computer, and the server stores it under that
// device (or a standalone server-hardware record).

// SourceRedfish is PowerSupply.Source for a supply read over Redfish.
const SourceRedfish = "redfish"

// Limits the server holds to as well.
const (
	MaxRedfishEvents = 200
	// MaxRedfishParts bounds the storage, memory and battery parts of one reading.
	MaxRedfishParts = 256
)

// The kinds of RedfishPart.
const (
	PartController = "controller"
	PartVolume     = "volume"
	PartDrive      = "drive"
	PartMemory     = "memory"
	PartBattery    = "battery"
)

// RedfishReport is one reading of one controller. Section.State is FactRead
// when the controller answered and its resources were read; Fingerprint is the
// SHA-256 of the certificate it presented, as lower-case hex, which the
// console shows and pins. Health is the computer's own rollup (OK, Warning,
// Critical, or empty when it gave none).
type RedfishReport struct {
	Section
	Fingerprint string `json:"fingerprint,omitempty"`
	Model       string `json:"model,omitempty"`
	PowerState  string `json:"powerState,omitempty"`
	Health      string `json:"health,omitempty"`
	// Sensors are temperatures and fans; Supplies the power supplies.
	Sensors  []Sensor       `json:"sensors,omitempty"`
	Supplies []PowerSupply  `json:"supplies,omitempty"`
	Events   []RedfishEvent `json:"events,omitempty"`
	// Parts are the storage controllers, volumes and drives, the memory modules
	// and the batteries the controller reports.
	Parts []RedfishPart `json:"parts,omitempty"`
}

// RedfishPart is one storage controller, volume, drive, memory module or
// battery as the controller reports it. Health is the controller's own word (OK,
// Warning, Critical, or empty); the server judges it, an unknown one is never OK.
type RedfishPart struct {
	Kind   string `json:"kind"`
	ID     string `json:"id"`
	Name   string `json:"name"`
	Health string `json:"health,omitempty"`
	Model  string `json:"model,omitempty"`
	// CapacityBytes of a volume, drive or memory module; 0 when not given.
	CapacityBytes int64 `json:"capacityBytes,omitempty"`
	// RAIDType of a volume (RAID1), ErrorCorrection of a memory module.
	Detail string `json:"detail,omitempty"`
	// LifeLeftPercent of a drive's media or a battery's health; nil when not given.
	LifeLeftPercent *int `json:"lifeLeftPercent,omitempty"`
	// FailurePredicted: the drive says it is about to fail.
	FailurePredicted bool `json:"failurePredicted,omitempty"`
}

// RedfishEvent is one entry of the controller's System Event Log. ID is the
// log's own entry id, unique within one log of one controller; the server
// keeps each ID once.
type RedfishEvent struct {
	ID       string    `json:"id"`
	Severity string    `json:"severity"`
	Created  time.Time `json:"created"`
	Message  string    `json:"message"`
	Code     string    `json:"code,omitempty"`
}

// The BMC reader's two requests (ADR-0098). The agent a site nominates asks
// for its controllers, with the accounts to read them, and sends one reading
// of each back. A device that is not the site's reader is answered with no
// targets. Both are signed POSTs; a server without them answers 404.
const (
	PathBMCTargets  = "/api/agent/v1/bmc/targets"
	PathBMCReadings = "/api/agent/v1/bmc/readings"
	// MaxBMCsPerSite bounds the list of one site, and so one request.
	MaxBMCsPerSite = 32
	// MaxBMCBody bounds the readings request.
	MaxBMCBody = 8 << 20
)

// BMCTarget is one controller to read: where it is, the account, and the
// certificate pinned for it (empty before the first reading). The password is
// held in memory for the reading and never written or logged.
type BMCTarget struct {
	ID       string `json:"id"`
	Address  string `json:"address"`
	Username string `json:"username"`
	Password string `json:"password"`
	Pin      string `json:"pin,omitempty"`
}

// BMCTargets answers PathBMCTargets.
type BMCTargets struct {
	Targets []BMCTarget `json:"targets"`
}

// BMCReading is one controller's reading, for the target of the same ID.
type BMCReading struct {
	ID     string        `json:"id"`
	Report RedfishReport `json:"report"`
}

// BMCReadings is the body of PathBMCReadings.
type BMCReadings struct {
	Readings []BMCReading `json:"readings"`
}
