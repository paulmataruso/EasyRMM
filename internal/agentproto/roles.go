package agentproto

// Role names a Windows role or feature the agent detects (ADR-0073). The
// set is fixed; the server drops names it does not know.
const (
	RoleADDS          = "ad_ds"
	RoleADCS          = "ad_cs"
	RoleDNS           = "dns"
	RoleDHCP          = "dhcp"
	RoleFileServer    = "file_server"
	RolePrintServer   = "print_server"
	RoleWindowsBackup = "windows_backup"
	RoleDefender      = "defender"
	// RoleGPMC is a domain controller with the Group Policy Management tools
	// (the GroupPolicy PowerShell module): ADR-0083 offers Group Policy there.
	RoleGPMC = "gpmc"
	// RoleHyperV is a server with the Hyper-V Virtual Machine Management
	// service (vmms) installed, running or not (ADR-0099).
	RoleHyperV = "hyperv"
	// RoleADFS is a federation server: the AD FS service and its PowerShell
	// module, configured or not (ADR-0137). A Web Application Proxy has the
	// service without the module and is not one.
	RoleADFS = "ad_fs"
	// RoleNPS is a server with the Network Policy Server (RADIUS) service, IAS, installed, running or not (ADR-0138).
	RoleNPS = "nps"
	// RoleADLDS is a server with the Active Directory Lightweight Directory Services role installed, with or without an
	// instance (ADR-0139).
	RoleADLDS = "ad_lds"
	// RoleADRMS is a server with the Active Directory Rights Management Server role service installed; unconfigured
	// until a cluster is set up on it (ADR-0140).
	RoleADRMS = "ad_rms"
)

// RoleNames lists every role name in a fixed order.
var RoleNames = []string{
	RoleADDS, RoleADCS, RoleDNS, RoleDHCP, RoleFileServer, RolePrintServer, RoleWindowsBackup, RoleDefender,
	RoleGPMC, RoleHyperV, RoleADFS, RoleNPS, RoleADLDS, RoleADRMS,
}

// Role states. Present is a role that is installed and set up; the others
// say why a role that was found is not fully there.
const (
	RolePresent      = "present"
	RoleUnconfigured = "unconfigured" // installed, not set up (DHCP without its parameters)
	RoleUnknown      = "unknown"      // found, but the state could not be read in time
	RolePassive      = "passive"      // Defender installed, another product active
	// RoleNotInstalled is a server without the Windows Server Backup feature:
	// reported so the console can offer to install it (ADR-0077).
	RoleNotInstalled = "not_installed"
)

// Role is one entry of Facts.Roles.
type Role struct {
	Name    string `json:"name"`
	State   string `json:"state"`
	Version string `json:"version,omitempty"`
}

// ValidRoleName reports whether name is one of RoleNames.
func ValidRoleName(name string) bool {
	for _, n := range RoleNames {
		if n == name {
			return true
		}
	}
	return false
}

// ValidRoleState reports whether state is one a role may carry.
func ValidRoleState(state string) bool {
	return state == RolePresent || state == RoleUnconfigured || state == RolePassive || state == RoleUnknown || state == RoleNotInstalled
}
