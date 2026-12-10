package agentproto

// PackageManagers is the state of the two package managers EasyRMM installs and
// verifies on every Windows computer, winget and Chocolatey (ADR-0112). The
// agent reads the report the "ensure package managers" step left on the
// computer and checks that each program is still there; it never starts them
// itself. nil from an agent that does not look, and on Linux. Added after
// protocol level 2, so an agent sends it only to a server of level 2 or higher.
type PackageManagers struct {
	Winget ManagerState `json:"winget"`
	Choco  ManagerState `json:"choco"`
	// CheckedAt is when the step last verified them (RFC 3339, UTC); empty when
	// it never ran on this computer.
	CheckedAt string `json:"checkedAt,omitempty"`
}

// ManagerState is one package manager.
type ManagerState struct {
	// Present says its program is on the computer now.
	Present bool `json:"present"`
	// OK says the step ran it and it worked: winget answered its version and
	// listed its sources, Chocolatey answered its version. Never true for a
	// program that is not Present.
	OK      bool   `json:"ok"`
	Version string `json:"version,omitempty"`
	// Reason says, in a short sentence, why it is not OK; empty when it is.
	Reason string `json:"reason,omitempty"`
}

// Limits of the report.
const (
	MaxManagerText = 200
	// PackageManagersFileMax is the most bytes read of the step's report.
	PackageManagersFileMax = 8 << 10
)
