// Package replica is Hyper-V wave 2's Replica work package (WP-R, ADR-0117): the host's replication settings, enabling replication of a
// virtual machine to another Hyper-V host, a test failover, a planned failover in two parts, reversing the replication and removing it.
// It replicates over Kerberos and HTTP (port 80), which is not encrypted on the network, so the server refuses replica_configure_host and
// replica_enable unless the organization allows it (hyperv.CheckUnencryptedReplica, called from the operation preflight). Certificate
// Replica is wave 3.
//
// The rules the package keeps (the failure-safety layer, ADR-0099, and the owner's decisions):
//   - Every action finds its VM by ID, and reads the VM's REAL replication mode and state on the computer under the journal's mutex, and
//     again before every step, then allows only the transitions of the (state, action) table (table.go, src/lib.txt).
//   - An action that changes things for longer than a call is an operation: the runner journals its steps, writes down where it is safely
//     paused, and never continues after a restart of the host. Nothing is ever canceled by a timer.
//   - A planned failover is two journalled operations, one on each host (the runner works on one computer, and no script reaches another):
//     replica_failover_planned on the primary (shut the guest down, send the last changes), then replica_reverse on the replica (fail over,
//     reverse). The server allows the second only after the first has succeeded and nothing came after it; the first is canceled only
//     before the second has started.
//   - replica_remove calls Remove-VMReplication and nothing else. No script of this package deletes a file, a VM or a disk, and none records a
//     file as a leftover, so the leftover deletion never reaches a replica VM's configuration or its virtual TPM.
package replica

import (
	"embed"
	"regexp"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Operation kinds. replica_configure is not among the three the foundation reserved: a plain action never reaches the server's operation
// preflight, which is where the organization's setting is enforced, so the host configuration is an operation too (see NOTES in the report).
const (
	KindConfigure = "replica_configure"
	// KindUnconfigure undoes it (replica_unconfigure_host).
	KindUnconfigure = "replica_unconfigure"
	KindEnable      = "replica_enable"
	KindPlanned     = "replica_failover_planned"
	KindReverse     = "replica_reverse"
	// KindUnplanned is the replica raised while its primary is down (ADR-0115 section 6.2): one operation on the replica host, naming the
	// primary as its peer.
	KindUnplanned = "replica_failover_unplanned"
)

// ParamPrimaryServer is the server-only parameter of an unplanned failover: the name of the primary the server found to be down. The replica host
// refuses unless its replica's own primary server is that host.
const ParamPrimaryServer = "_primaryServer"

// ServerPattern is a host name or a fully qualified name of the other server.
var ServerPattern = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?$`)

var (
	// drop is what a replication change leaves stale: the VM list and detail, the tasks and this package's own read. The inventory is never
	// dropped (the cluster guard and the alerts read it).
	drop = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.replica_status", "hyperv.replica_recovery_points"}

	frequencies = []string{"30", "300", "900"}
	testModes   = []string{"start", "stop"}
	plannedMode = []string{"prepare", "cancel"}
)

func serverParam(name string) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Text, Required: true, Min: 1, Max: 253, Pattern: ServerPattern}
}

// PeerParam is the other Hyper-V host of a two-host operation: a device of the same organization. The server checks it (hyperv.checkReplica)
// and records it as the operation's peer, so both hosts are held, locked and audited.
func PeerParam() winmod.Param {
	return winmod.Param{Name: "peerDeviceId", Type: winmod.GUID, Required: true}
}

func boolParam(name string) winmod.Param { return winmod.Param{Name: name, Type: winmod.Bool} }

// Actions are the package's actions (FOUNDATION section 4, ADR-0115 section 6):
//
//	replica_configure_host     tier 3, hyperv.manage, operation "replica_configure"; the organization must allow an unencrypted replica
//	replica_unconfigure_host   tier 3, hyperv.manage, operation "replica_unconfigure"; undoes it, without the opt-in; notOurs turns off a server
//	                           EasyRMM did not set up, and nothing else
//	replica_enable             tier 3, hyperv.manage, operation "replica_enable", peer; needs the opt-in
//	replica_status             read, hyperv.view
//	replica_failover_test      tier 3, hyperv.manage; starts a test failover, or removes the test virtual machine
//	replica_failover_planned   tier 3, hyperv.destroy (it stops the primary virtual machine), operation "replica_failover_planned", peer
//	replica_reverse            tier 3, hyperv.destroy, operation "replica_reverse", peer
//	replica_remove             tier 3, hyperv.destroy; Remove-VMReplication only
//	replica_suspend            tier 2, hyperv.manage; pauses a replicating primary
//	replica_resume             tier 1, hyperv.manage; a suspended primary, or one in error
//	replica_resync             tier 2, hyperv.manage; a primary waiting to be resynchronized
//	replica_recovery_points    read, hyperv.view; what a replica can be failed over to
//	replica_failover_unplanned tier 3, hyperv.destroy, operation "replica_failover_unplanned", peer; the primary is down (ADR-0115 section 6.2)
//	replica_failover_complete  tier 3, hyperv.destroy; makes a failover final (Hyper-V removes the other recovery points)
//	replica_failover_rollback  tier 3, hyperv.destroy; returns a failed-over replica to a waiting one (the VM is turned off, its writes discarded)
func Actions() []winmod.Action {
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}
	with := func(extra ...winmod.Param) []winmod.Param { return append(append([]winmod.Param{}, vm...), extra...) }
	manage, destroy, view := rbac.PermHyperVManage, rbac.PermHyperVDestroy, rbac.PermHyperVView

	configure := hvlib.DeviceSubject(hvlib.Tier3(src, "replica_configure_host", "Allow this host to receive replicas", 120, manage, "device",
		hvlib.Device(), serverParam("primaryServer"), hvlib.Path("storagePath", true), hvlib.OpID(true)))
	configure.Operation = KindConfigure

	// It only takes away, so it does not ask for the organization's opt-in: a host must be able to stop when the opt-in is withdrawn.
	unconfigure := hvlib.DeviceSubject(hvlib.Tier3(src, "replica_unconfigure_host", "Stop this host receiving replicas", 120, manage, "device",
		hvlib.Device(), boolParam("notOurs"), hvlib.OpID(true)))
	unconfigure.Operation = KindUnconfigure

	enable := hvlib.Tier3(src, "replica_enable", "Replicate a virtual machine to another host", 120, manage, "vmName",
		with(PeerParam(), serverParam("replicaServer"),
			winmod.Param{Name: "frequencySeconds", Type: winmod.Enum, Values: frequencies},
			winmod.Param{Name: "recoveryPoints", Type: winmod.Int, Min: 0, Max: 24},
			boolParam("compression"), hvlib.OpID(true))...)
	enable.Operation = KindEnable

	planned := hvlib.Tier3(src, "replica_failover_planned", "Prepare a planned failover", 120, destroy, "vmName",
		with(PeerParam(), winmod.Param{Name: "mode", Type: winmod.Enum, Values: plannedMode}, boolParam("startAfter"), hvlib.OpID(true))...)
	planned.Operation, planned.EndsVM = KindPlanned, true
	planned.Check = checkPlanned

	reverse := hvlib.Tier3(src, "replica_reverse", "Fail over to the replica and reverse the replication", 120, destroy, "vmName",
		with(PeerParam(), winmod.Param{Name: "switchOver", Type: winmod.Bool, Required: true}, boolParam("startVm"), hvlib.OpID(true))...)
	reverse.Operation, reverse.EndsVM = KindReverse, true

	// The server lets it start only when the primary is down three ways and the person typed "SPLIT-BRAIN <vmName>" (hyperv.checkUnplanned, and
	// the read of the primary in jobs that must not succeed).
	unplanned := hvlib.Tier3(src, "replica_failover_unplanned", "Fail over to the replica while the primary is down", 120, destroy, "vmName",
		with(PeerParam(), winmod.Param{Name: "recoveryPointId", Type: winmod.GUID}, boolParam("startVm"), hvlib.OpID(true))...)
	unplanned.Operation = KindUnplanned

	for _, a := range []*winmod.Action{&configure, &unconfigure, &enable, &planned, &reverse, &unplanned} {
		a.Decode, a.Wait, a.Invalidates = winmod.Typed[Started](), hvlib.WaitTier3, drop
		a.AuditFromResult = []string{"opId", "state"}
	}
	for _, a := range []*winmod.Action{&enable, &planned, &reverse, &unplanned} {
		a.Guard = hvlib.GuardNotClustered
	}

	status := hvlib.Read(src, "replica_status", "Read a host's or a virtual machine's replication", 120, view,
		winmod.Param{Name: "vmId", Type: winmod.GUID})
	// The server keeps the last read: its failover rules read the VM's real replication on a host from it (hyperv.SeenMaxAge), so a read of the host
	// is stored, and a tab that is open reads it again at least every two minutes.
	status.Decode, status.Freshness = winmod.Typed[Status](), winmod.ReadFreshness

	test := hvlib.Tier3(src, "replica_failover_test", "Test the replica", 300, manage, "vmName",
		with(winmod.Param{Name: "mode", Type: winmod.Enum, Values: testModes, Required: true})...)
	remove := hvlib.Tier3(src, "replica_remove", "Remove a virtual machine's replication", 120, destroy, "vmName", vm...)
	for _, a := range []*winmod.Action{&test, &remove} {
		a.Decode, a.Wait, a.Invalidates, a.Guard = winmod.Typed[Done](), hvlib.WaitTier3, drop, hvlib.GuardNotClustered
		// The server refuses them while a planned failover of the VM is in flight (hyperv.checkReplicaPlain); they make no record.
		a.Gated = true
		a.AuditFromResult = []string{"old", "new"}
	}
	suspend := hvlib.Tier2(src, "replica_suspend", "Suspend a virtual machine's replication", 120, manage, "vmName", vm...)
	resume := hvlib.Change(src, "replica_resume", "Resume a virtual machine's replication", 120, manage, vm...)
	resync := hvlib.Tier2(src, "replica_resync", "Resynchronize a virtual machine's replica", 300, manage, "vmName", vm...)
	for _, a := range []*winmod.Action{&suspend, &resume, &resync} {
		a.Decode, a.Wait, a.Invalidates, a.Guard = winmod.Typed[Done](), hvlib.WaitChange, drop, hvlib.GuardNotClustered
		a.Gated = true
		a.AuditFromResult = []string{"old", "new"}
	}

	// Completing or rolling back a failover that waits for completion: one call each, gated like replica_remove (refused while a planned failover
	// of the VM is in flight). A roll back turns the virtual machine off if it runs and discards what it wrote on this host (S9).
	complete := hvlib.Tier3(src, "replica_failover_complete", "Complete a failover", 120, destroy, "vmName", vm...)
	rollback := hvlib.Tier3(src, "replica_failover_rollback", "Roll back a failover", 120, destroy, "vmName", vm...)
	rollback.EndsVM = true
	for _, a := range []*winmod.Action{&complete, &rollback} {
		a.Decode, a.Wait, a.Invalidates, a.Guard = winmod.Typed[Done](), hvlib.WaitTier3, drop, hvlib.GuardNotClustered
		a.Gated = true
		a.AuditFromResult = []string{"old", "new"}
	}

	points := hvlib.Read(src, "replica_recovery_points", "Read a replica's recovery points", 120, view,
		winmod.Param{Name: "vmId", Type: winmod.GUID, Required: true})
	points.Decode = winmod.Typed[RecoveryPoints]()

	return []winmod.Action{configure, unconfigure, status, enable, test, planned, reverse, remove, suspend, resume, resync, points, unplanned, complete, rollback}
}

// checkPlanned: only a cancel says whether to start the virtual machine again.
func checkPlanned(params map[string]any) error {
	if m, _ := params["mode"].(string); m != "cancel" {
		if _, ok := params["startAfter"]; ok {
			return apperr.Invalid("params.startAfter", "Only canceling a prepared failover says whether to start the virtual machine again.")
		}
	}
	return nil
}
