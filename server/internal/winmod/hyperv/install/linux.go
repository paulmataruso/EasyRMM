package install

import (
	"net/netip"
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

// The Linux install is native: the host's agent opens SSH to the guest itself (agent/hvssh), so no script exists, and a password or a
// key never passes through a transcript or a pipe. The agent proves the address again, whatever these parameters say.
var (
	// sshAddress is a literal address, with an interface zone for a link-local IPv6 one: no name, no port, nothing after it.
	sshAddress = regexp.MustCompile(`^[0-9A-Fa-f:.]{2,45}(%[A-Za-z0-9_ ()\-]{1,40})?$`)
	// sshHostKey is the SHA-256 fingerprint of the guest's host key, as ssh-keygen -l prints it.
	sshHostKey = regexp.MustCompile(`^SHA256:[A-Za-z0-9+/]{43}$`)
	// curlPin is curl's public-key pin of the server's certificate.
	curlPin = regexp.MustCompile(`^sha256//[A-Za-z0-9+/]{43}=$`)
)

// SSHPrivateKeyMax is the longest private key, as base64 of its PEM, a request may carry: a parameter holds no line break, so the
// console sends the key encoded.
const SSHPrivateKeyMax = 24000

func sshAddressParam() winmod.Param {
	return winmod.Param{Name: "sshAddress", Type: winmod.Text, Required: true, Min: 2, Max: 90, Pattern: sshAddress, Check: func(s string) string {
		if _, err := netip.ParseAddr(s); err != nil {
			return "This must be one IP address, without a port."
		}
		return ""
	}}
}

func sshPortParam() winmod.Param {
	return winmod.Param{Name: "sshPort", Type: winmod.Int, Min: 1, Max: 65535}
}

func sshHostKeyParam() winmod.Param {
	return winmod.Param{Name: "sshHostKey", Type: winmod.Text, Required: true, Min: 50, Max: 50, Pattern: sshHostKey}
}

func sshAccount() []winmod.Param {
	return []winmod.Param{
		guestUser(),
		{Name: "guestPassword", Type: winmod.Text, Secret: true, Max: 1024},
		{Name: "sshPrivateKey", Type: winmod.Text, Secret: true, Max: SSHPrivateKeyMax},
		{Name: "sshKeyPassphrase", Type: winmod.Text, Secret: true, Max: 1024},
		{Name: "sudoPassword", Type: winmod.Text, Secret: true, Max: 1024},
	}
}

func curlPinParam() winmod.Param {
	return winmod.Param{Name: "curlPin", Type: winmod.Text, Max: 52, Pattern: curlPin}
}

func native(name, label string, timeout int, wait time.Duration, params ...winmod.Param) winmod.Action {
	return winmod.Action{
		Module: modules.HyperV, Name: "hyperv." + name, Label: label, Version: 1, Native: "hyperv." + name,
		Params: params, Permission: rbac.PermHyperVManage, Timeout: timeout, Wait: wait, Keep: hvlib.ReadKeep,
	}
}

func join(groups ...[]winmod.Param) []winmod.Param {
	var out []winmod.Param
	for _, g := range groups {
		out = append(out, g...)
	}
	return out
}

// LinuxActions are the four native actions of the install into a Linux guest (plan section 7.3, contract). The probe reads the host key
// and sends no credential. The check logs in and reads. The start and the clean-up change the guest, so they are destructive: the VM's
// name typed and a step-up, as the Windows ones are.
func LinuxActions() []winmod.Action {
	where := []winmod.Param{sshAddressParam(), sshPortParam(), sshHostKeyParam()}

	probe := native(hvaccess.ActionVMAgentSSHProbe, "Read a Linux virtual machine's SSH key", 45, time.Minute,
		hvlib.VMID(), sshAddressParam(), sshPortParam())
	probe.Decode = winmod.Typed[hvaccess.VMAgentSSHProbeResult]()

	check := native(hvaccess.ActionVMAgentSSHPreflight, "Check that a Linux virtual machine can install the agent", 120, 2*time.Minute,
		join([]winmod.Param{hvlib.VMID(), urlParam(), curlPinParam(), alsoParam()}, where, sshAccount())...)
	check.Decode = winmod.Typed[PreflightResult]()

	start := native(hvaccess.ActionVMAgentInstallSSHStart, "Install the EasyRMM agent in a Linux virtual machine", 150, 2*time.Minute,
		join([]winmod.Param{hvlib.VMID(), hvlib.VMName(), installParam(), urlParam(), curlPinParam()}, where, sshAccount(),
			[]winmod.Param{{Name: "token", Type: winmod.Text, Required: true, Secret: true, Min: 16, Max: 256}})...)
	start.Keep, start.Changes, start.Destructive, start.Subject = hvlib.ChangeKeep, true, true, "vmName"
	start.Decode = winmod.Typed[hvaccess.VMAgentInstallSSHStartResult]()

	clean := native(hvaccess.ActionVMAgentSSHCleanup, "Clean up what an agent install left in a Linux virtual machine", 120, 2*time.Minute,
		join([]winmod.Param{hvlib.VMID(), hvlib.VMName(), installParam()}, where, sshAccount())...)
	clean.Keep, clean.Changes, clean.Destructive, clean.Subject = hvlib.ChangeKeep, true, true, "vmName"
	clean.Decode = winmod.Typed[CleanupResult]()

	return []winmod.Action{probe, check, start, clean}
}
