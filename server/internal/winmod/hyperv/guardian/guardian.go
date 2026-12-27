// Package guardian is the vTPM guardian work package of ADR-0115 (section 8), W3-6a: the reads of a virtual machine's key protector and of a
// host's guardians, the public part of a host's local guardian, and the per-VM grant that lets a second host open a virtual machine's TPM
// without moving a private key. The guardian copy (W3-6b) is not here.
package guardian

import (
	"embed"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Action names, for the server's gate and the destination check (hyperv/tpm_gate.go).
const (
	StatusAction    = "hyperv.vm_tpm_status"
	GuardiansAction = "hyperv.host_guardians"
	ExportAction    = "hyperv.guardian_export_public"
	GrantAction     = "hyperv.vm_tpm_grant_host"

	// KindGrant is the grant's operation kind (contract section 6.6: import_guardian, grant, start).
	KindGrant = "tpm_grant"
)

// The snapshots a grant makes stale: the VM's TPM read, the host's guardians, and the VM's detail and the tasks.
var drops = []string{StatusAction, GuardiansAction, "hyperv.vm_get", "hyperv.tasks"}

// Actions are the package's four actions (ADR-0115 sections 8.2 and 8.4, section 9):
//
//	vm_tpm_status           read, hyperv.view: one VM's TPM and key protector (owner and guardians, public data)
//	host_guardians          read, hyperv.view: the host's guardians, which have their private keys here, and its HGS client
//	guardian_export_public  read, hyperv.view: the public part of the host's local guardian, for another host to name it
//	vm_tpm_grant_host       tier 3, hyperv.trust, operation tpm_grant: another host may open the VM's TPM
func Actions() []winmod.Action {
	status := hvlib.Read(src, "vm_tpm_status", "Read a virtual machine's TPM", 120, rbac.PermHyperVView, hvlib.VMID())
	status.Decode, status.Freshness = winmod.Typed[TPMStatus](), time.Minute

	guardians := hvlib.Read(src, "host_guardians", "Read the host's guardians", 120, rbac.PermHyperVView)
	guardians.Decode, guardians.Freshness = winmod.Typed[HostGuardians](), time.Minute

	export := hvlib.Read(src, "guardian_export_public", "Read the public part of the host's guardian", 120, rbac.PermHyperVView)
	export.Decode, export.Freshness = winmod.Typed[PublicGuardian](), time.Minute

	grant := hvlib.Tier3(src, "vm_tpm_grant_host", "Let another host open a virtual machine's TPM", 180, rbac.PermHyperVTrust, "vmName",
		hvlib.VMID(), hvlib.VMName(), winmod.Param{Name: "peerDeviceId", Type: winmod.GUID, Required: true},
		winmod.Param{Name: "startVm", Type: winmod.Bool}, hvlib.OpID(true))
	grant.Decode, grant.Operation, grant.AuditFromResult = winmod.Typed[Started](), KindGrant, []string{"opId"}
	grant.Guard, grant.Invalidates, grant.Wait = hvlib.GuardNotClustered, drops, hvlib.WaitTier3

	return []winmod.Action{status, guardians, export, grant}
}
