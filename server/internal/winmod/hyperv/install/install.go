// Package install is the Hyper-V module's part of the one-click agent install (ADR-0104, plan section 7): what the host reads
// about a virtual machine with no guest credential (vm_agent_probe, vm_agent_install_status), the checks a Windows guest must pass
// before anything is written (vm_agent_preflight), the install itself through PowerShell Direct (vm_agent_install_start) and the
// clean-up of what one install left (vm_agent_install_cleanup). The Linux install is four native actions of the agent (linux.go, agent/hvssh).
//
// The rules it keeps:
//   - The guest's work is one self-contained function that runs inside the VM (Invoke-GuestInstallBlock). Its six steps are ordered
//     so that a cut after any of them leaves nothing live: the token file is written last and the task started after it.
//   - A password and the token reach the host's script as stdin values and the guest as byte or character data in one session's
//     argument list. Neither is ever a command-line value, a literal, a parameter of the installer, or text in a journal entry.
//   - Everything the guest writes (progress, names, addresses) is untrusted text: cut, stripped of control characters, matched
//     against fixed lists, never used in a path or a decision beyond the Windows hint.
package install

import (
	"embed"
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// OperationKind is the kind of the journal entry of an install (the operations schema's `kind`).
const OperationKind = "agent_install"

var (
	// installID is an install's ID: a lower-case GUID. Its first eight characters name the guest's folder and tasks.
	installID = regexp.MustCompile(`^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`)
	// serverURL is the address a guest installs from: https, a name or an address, a port, nothing after it.
	serverURL = regexp.MustCompile(`^https://[A-Za-z0-9.\-\[\]:]{1,253}$`)
	// keyPin is the SHA-256 of the server's public key, as hex.
	keyPin = regexp.MustCompile(`^[0-9A-Fa-f]{64}$`)
)

func installParam() winmod.Param {
	return winmod.Param{Name: "installId", Type: winmod.Text, Required: true, Min: 36, Max: 36, Pattern: installID}
}
func urlParam() winmod.Param {
	return winmod.Param{Name: "serverUrl", Type: winmod.Text, Required: true, Min: 9, Max: 260, Pattern: serverURL}
}
func pinParam() winmod.Param {
	return winmod.Param{Name: "keyPin", Type: winmod.Text, Max: 64, Pattern: keyPin}
}

// alsoURLs are the other origins the installed agents will use, besides the server address: space-separated, up to four.
var alsoURLs = regexp.MustCompile(`^https://[A-Za-z0-9.\-\[\]:]{1,253}( https://[A-Za-z0-9.\-\[\]:]{1,253}){0,3}$`)

func alsoParam() winmod.Param {
	return winmod.Param{Name: "alsoUrls", Type: winmod.Text, Max: 1100, Pattern: alsoURLs}
}
func guestUser() winmod.Param {
	return winmod.Param{Name: "guestUser", Type: winmod.Text, Required: true, Min: 1, Max: 255}
}
func guestPassword() winmod.Param {
	return winmod.Param{Name: "guestPassword", Type: winmod.Text, Required: true, Secret: true, Min: 1, Max: 1024}
}
func osParam() winmod.Param {
	return winmod.Param{Name: "os", Type: winmod.Enum, Required: true, Values: []string{"windows", "linux"}}
}

// Actions are this package's actions (plan section 10.1). Probe and status are reads with no credential. Preflight takes
// the guest account and is a read: it changes nothing. Start is a Hyper-V operation of kind agent_install, journaled
// before the guest session opens, holds no restart (it changes the guest only) and needs the VM's name typed and a step-up.
// Clean-up is tier 3 as well. The timeouts are longer than the plan's table (30 and 60 seconds): the spike measured 26 to 41
// seconds for the first sign-in of an account in a guest, and a broken session gives up only after 30.
func Actions() []winmod.Action {
	probe := hvlib.Read(src, "vm_agent_probe", "Read what a virtual machine says about itself", 40, rbac.PermHyperVManage, hvlib.VMID())
	probe.Decode, probe.Wait = probeDecode, 30*time.Second

	preflight := hvlib.Read(src, "vm_agent_preflight", "Check that a virtual machine can install the agent", 120, rbac.PermHyperVManage,
		hvlib.VMID(), osParam(), urlParam(), pinParam(), alsoParam(), guestUser(), guestPassword())
	preflight.Decode, preflight.Wait = winmod.Typed[PreflightResult](), time.Minute

	start := hvlib.Tier3(src, "vm_agent_install_start", "Install the EasyRMM agent in a virtual machine", 150, rbac.PermHyperVManage, "vmName",
		hvlib.VMID(), hvlib.VMName(), installParam(), urlParam(), pinParam(), guestUser(), guestPassword(),
		winmod.Param{Name: "token", Type: winmod.Text, Required: true, Secret: true, Min: 16, Max: 256}, hvlib.OpID(true))
	start.Operation, start.NoHold = OperationKind, true
	start.Decode, start.Wait = winmod.Typed[StartResult](), 2*time.Minute

	status := hvlib.Read(src, "vm_agent_install_status", "Read the progress of an agent install", 20, rbac.PermHyperVView, hvlib.VMID(), installParam())
	status.Decode, status.Wait = winmod.Typed[StatusResult](), 30*time.Second

	cleanup := hvlib.Tier3(src, "vm_agent_install_cleanup", "Clean up what an agent install left in a virtual machine", 120, rbac.PermHyperVManage, "vmName",
		hvlib.VMID(), hvlib.VMName(), installParam(), osParam(), guestUser(), guestPassword())
	cleanup.Decode, cleanup.Wait = winmod.Typed[CleanupResult](), 2*time.Minute

	return append([]winmod.Action{probe, preflight, start, status, cleanup}, LinuxActions()...)
}
