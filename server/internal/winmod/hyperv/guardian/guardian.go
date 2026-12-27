// Package guardian is the vTPM guardian work package of ADR-0115 (section 8). W3-6a: the reads of a virtual machine's key protector and of a
// host's guardians, the public part of a host's local guardian, and the per-VM grant that lets a second host open a virtual machine's TPM
// without moving a private key. W3-6b: the guardian copy (section 8.5), the fallback when the grant cannot be used, which moves a guardian's
// private keys to a second host inside an envelope only that host's one-time key opens, and the removal of a guardian EasyRMM added
// (section 8.6).
package guardian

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

// Action names, for the server's gate and the destination check (hyperv/tpm_gate.go).
const (
	StatusAction    = "hyperv.vm_tpm_status"
	GuardiansAction = "hyperv.host_guardians"
	ExportAction    = "hyperv.guardian_export_public"
	GrantAction     = "hyperv.vm_tpm_grant_host"
	ReceiveAction   = "hyperv.guardian_receive"
	SendAction      = "hyperv.guardian_send"
	ImportAction    = "hyperv.guardian_import"
	RemoveAction    = "hyperv.guardian_remove"

	// KindGrant is the grant's operation kind (contract section 6.6: import_guardian, grant, start).
	KindGrant = "tpm_grant"
	// KindReceive is the guardian copy's operation kind, on the host that gets the guardian (contract section 6.6: key, await, forget_key).
	KindReceive = "guardian_receive"
	// ControlImport is guardian_import's control of the receive (winmod.ControlGuardianImport).
	ControlImport = winmod.ControlGuardianImport

	// EnvelopeField is the send's result field that holds the envelope. It is withheld: the server reads it for the import and never
	// serves it, and it goes when the import has used it or after EnvelopeKeep (hyperv/guardian_gate.go).
	EnvelopeField = "envelope"
	// EnvelopeKeep is how long a send's envelope is kept for its import, and the send's whole result (ADR-0115 section 8.5: ten minutes).
	EnvelopeKeep = 10 * time.Minute
	// EnvelopeSecret is the name the import's job carries the envelope under: a secret of the job, sealed apart and placed in its
	// parameters at delivery only (never in its stored parameters or its audit row).
	EnvelopeSecret = "envelope"
)

// thumbprint is a certificate's SHA-1 thumbprint as the reads print it.
var thumbprint = regexp.MustCompile(`^[0-9A-F]{40}$`)

func thumbParams() []winmod.Param {
	return []winmod.Param{
		{Name: "signingThumbprint", Type: winmod.Text, Required: true, Min: 40, Max: 40, Pattern: thumbprint},
		{Name: "encryptionThumbprint", Type: winmod.Text, Required: true, Min: 40, Max: 40, Pattern: thumbprint},
	}
}

// sourceName is the name of the host the guardian comes from: the subject a person types for the receive and the import (the send's is
// the same name, its own computer's), so that one typed name covers the three requests of a copy. The server checks it is that host's.
func sourceName() winmod.Param {
	return winmod.Param{Name: "sourceName", Type: winmod.Name, Required: true, Max: 64}
}

// The snapshots a grant makes stale: the VM's TPM read, the host's guardians, and the VM's detail and the tasks.
var drops = []string{StatusAction, GuardiansAction, "hyperv.vm_get", "hyperv.tasks"}

// Actions are the package's eight actions (ADR-0115 sections 8.2, 8.4 to 8.6, section 9):
//
//	vm_tpm_status           read, hyperv.view: one VM's TPM and key protector (owner and guardians, public data)
//	host_guardians          read, hyperv.view: the host's guardians, which have their private keys here, and its HGS client
//	guardian_export_public  read, hyperv.view: the public part of the host's local guardian, for another host to name it
//	vm_tpm_grant_host       tier 3, hyperv.trust, operation tpm_grant: another host may open the VM's TPM
//	guardian_receive        tier 3, hyperv.trust, operation guardian_receive: this host makes a one-time key and waits for a guardian
//	guardian_send           tier 3, hyperv.trust, gated: the guardian, with its keys, encrypted to the receiving host's one-time key
//	guardian_import         tier 3, hyperv.trust, control of the receive: the envelope opened, the guardian added, not exportable
//	guardian_remove         tier 3, hyperv.trust: a guardian EasyRMM added goes, unless a virtual machine here needs it
//
// The receive, the send and the import are one copy: the console asks for them in that order with one typed name (the source host's) and
// one step-up.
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

	receive := hvlib.Tier3(src, "guardian_receive", "Receive another host's guardian", 180, rbac.PermHyperVTrust, "sourceName",
		append([]winmod.Param{hvlib.OpID(true), {Name: winmod.ParamPairOpID, Type: winmod.GUID, Required: true},
			{Name: winmod.ParamPeerDeviceID, Type: winmod.GUID, Required: true}, sourceName()}, thumbParams()...)...)
	receive.Decode, receive.Operation, receive.AuditFromResult = winmod.Typed[Started](), KindReceive, []string{"opId"}
	receive.Invalidates, receive.Wait = []string{GuardiansAction, "hyperv.tasks"}, hvlib.WaitTier3

	send := hvlib.DeviceSubject(hvlib.Tier3(src, "guardian_send", "Send this host's guardian to another host", 120, rbac.PermHyperVTrust, "device",
		append([]winmod.Param{hvlib.Device(), {Name: winmod.ParamPairOpID, Type: winmod.GUID, Required: true},
			{Name: winmod.ParamPeerDeviceID, Type: winmod.GUID, Required: true}}, thumbParams()...)...))
	send.Decode, send.Gated, send.Wait, send.Keep = winmod.Typed[Sent](), true, hvlib.WaitTier3, EnvelopeKeep
	send.Withheld = []string{EnvelopeField}
	send.AuditFromResult = []string{"pairOpId", "signingThumbprint", "encryptionThumbprint", "keyId", "envelopeLength", "envelopeSha256"}

	imp := hvlib.Tier3(src, "guardian_import", "Add the copied guardian to this host", 180, rbac.PermHyperVTrust, "sourceName",
		hvlib.OpID(true), hvlib.Epoch(true), sourceName())
	imp.Decode, imp.Control, imp.Wait, imp.Keep = winmod.Typed[Imported](), ControlImport, hvlib.WaitTier3, EnvelopeKeep
	imp.Invalidates = []string{GuardiansAction, StatusAction, "hyperv.tasks"}
	imp.AuditFromResult = []string{"guardianName", "signingThumbprint", "encryptionThumbprint", "certificatesAdded", "exportable", "keyDeleted"}

	remove := hvlib.DeviceSubject(hvlib.Tier3(src, "guardian_remove", "Remove a guardian EasyRMM added", 180, rbac.PermHyperVTrust, "device",
		append([]winmod.Param{hvlib.Device()}, thumbParams()...)...))
	remove.Decode, remove.Wait = winmod.Typed[Removed](), hvlib.WaitTier3
	remove.Invalidates = []string{GuardiansAction, StatusAction}
	remove.AuditFromResult = []string{"name", "signingThumbprint", "encryptionThumbprint", "keysDeleted", "certificatesRemoved"}

	return []winmod.Action{status, guardians, export, grant, receive, send, imp, remove}
}
