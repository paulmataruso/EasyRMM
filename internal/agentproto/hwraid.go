package agentproto

// Hardware RAID controllers (ADR-0065, slice 8, amended 2026-12-04): what the
// controller's own command-line tool (Broadcom/LSI StorCLI, Dell PERCCLI)
// says, read-only, where an operator installed the tool. EasyRMM never
// installs it and never sends it anything but a "show" command.

// ReasonNoRAIDTool: a disk sits behind a hardware RAID controller and no tool
// of the controller's maker is installed (unavailable).
const ReasonNoRAIDTool = "no_raid_tool"

// Limits on the lists below, which the server holds to as well.
const (
	MaxRAIDControllers = 8
	MaxRAIDVolumes     = 64
	MaxRAIDDrives      = 128
)

// HardwareRAIDReport is the controllers the tool listed. Section.State is
// FactRead when the tool answered; Tool names it ("storcli64", "perccli64").
type HardwareRAIDReport struct {
	Section
	Tool        string           `json:"tool,omitempty"`
	Controllers []RAIDController `json:"controllers,omitempty"`
}

// RAIDController is one controller. Status is the controller's own word
// ("Optimal", "Degraded", "Failed"). Battery is the state of the battery or
// cache vault module as the controller says it, empty when it has none.
type RAIDController struct {
	Index   int    `json:"index"`
	Model   string `json:"model"`
	Status  string `json:"status"`
	Battery string `json:"battery,omitempty"`
	// MemoryUncorrectable and MemoryCorrectable are the controller cache's
	// error counts, -1 when the tool gave none.
	MemoryUncorrectable int64        `json:"memoryUncorrectable"`
	MemoryCorrectable   int64        `json:"memoryCorrectable"`
	Volumes             []RAIDVolume `json:"volumes,omitempty"`
	Drives              []RAIDDrive  `json:"drives,omitempty"`
}

// RAIDVolume is one virtual drive: ID is "DG/VD" as the tool prints it, Type
// the level ("RAID1"), State the tool's abbreviation (Optl, Pdgd, Dgrd,
// OfLn).
type RAIDVolume struct {
	ID    string `json:"id"`
	Type  string `json:"type"`
	State string `json:"state"`
	Size  string `json:"size,omitempty"`
}

// RAIDDrive is one physical drive: Slot is "enclosure:slot" as the tool
// prints it, State the tool's abbreviation (Onln, Offln, UGood, UBad, Rbld,
// GHS, DHS, JBOD, Failed, Msng). The error counts are -1 when the tool gave
// none.
type RAIDDrive struct {
	Slot               string `json:"slot"`
	State              string `json:"state"`
	Size               string `json:"size,omitempty"`
	Interface          string `json:"interface,omitempty"`
	Media              string `json:"media,omitempty"`
	Model              string `json:"model,omitempty"`
	MediaErrors        int64  `json:"mediaErrors"`
	OtherErrors        int64  `json:"otherErrors"`
	PredictiveFailures int64  `json:"predictiveFailures"`
	// SMARTAlert is true when the drive flagged a SMART alert to the controller.
	SMARTAlert bool `json:"smartAlert,omitempty"`
}
