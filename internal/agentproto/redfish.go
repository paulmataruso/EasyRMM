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
