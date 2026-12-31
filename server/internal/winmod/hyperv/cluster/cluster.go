// Package cluster is the failover cluster work package of ADR-0115 (section 7): the cluster as the node that is asked
// sees it (W3-8a), and what EasyRMM does to a clustered virtual machine (W3-8b): a live or quick move of its role to
// another node, as a pair like a move between hosts, its storage to a cluster shared volume, and stopping its role and
// bringing it online. Everything else about a clustered virtual machine stays read only (ADR-0099), but for two settings
// of its adapters (network.ClusterNicOnly).
package cluster

import (
	"embed"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Action names and operation kinds, for the server's gate (hyperv/cluster_gate.go).
const (
	StatusAction      = "hyperv.cluster_status"
	ReceiveAction     = "hyperv.cluster_vm_receive"
	MoveAction        = "hyperv.cluster_vm_move"
	MoveStorageAction = "hyperv.cluster_vm_move_storage"
	StartAction       = "hyperv.cluster_role_start"
	StopAction        = "hyperv.cluster_role_stop"
	TurnOffAction     = "hyperv.cluster_role_turn_off"

	KindReceive = "cluster_receive"
	KindMove    = "cluster_move"

	// ParamNode is the target node's name as that node reported it (its cluster_status read), injected by the server: the
	// owner node never takes a node name from a request.
	ParamNode = "_node"
	// ParamReceive is what the receive recorded on the target node (its virtual switches), injected into the move by the
	// server from the receive's journal.
	ParamReceive = "_receive"

	// MaxSizeMb bounds the console's estimate of what a storage move writes (a parameter is at most 2^31-1).
	MaxSizeMb = 1 << 30
)

// What a move makes stale on a node: the list, the VM's detail, the tasks, the disks and the cluster itself.
var drops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vhd_list", StatusAction}

// Actions are the package's actions (ADR-0115 sections 7 and 9):
//
//	cluster_status            a read, stored and fresh for a minute
//	cluster_vm_receive        tier 3, hyperv.manage, on the target node: operation cluster_receive, the receive half of a pair
//	cluster_vm_move           tier 3, hyperv.manage, on the owner node: operation cluster_move, the send half
//	cluster_vm_move_storage   tier 2, hyperv.manage, on the owner node: operation storage_move, run by the transfer package's steps
//	cluster_role_start        tier 1, hyperv.operate, on any node: the cluster's own bring-online of a role
//	cluster_role_stop         tier 2, hyperv.operate, on the owner node: shut down the guest or save the machine
//	cluster_role_turn_off     tier 3, hyperv.operate, on the owner node: turn the machine off
func Actions() []winmod.Action {
	manage := rbac.PermHyperVManage
	group := winmod.Param{Name: "groupId", Type: winmod.GUID, Required: true}
	peer := winmod.Param{Name: winmod.ParamPeerDeviceID, Type: winmod.GUID, Required: true}
	pair := winmod.Param{Name: winmod.ParamPairOpID, Type: winmod.GUID, Required: true}
	kind := winmod.Param{Name: "type", Type: winmod.Enum, Required: true, Values: []string{"live", "quick"}}
	bind := []string{"groupId", "vmId", "vmName", "type"}

	status := hvlib.Read(src, "cluster_status", "Read the failover cluster", 120, rbac.PermHyperVView)
	status.Decode, status.Freshness = winmod.Typed[Status](), time.Minute

	receive := hvlib.Tier3(src, "cluster_vm_receive", "Prepare a node to receive a clustered virtual machine", 180, manage, "vmName",
		group, hvlib.VMID(), hvlib.VMName(), peer, kind, pair, hvlib.OpID(true))
	receive.Operation = KindReceive
	receive.Pair = &winmod.PairSpec{Role: winmod.PairReceive, Partner: KindMove, Bind: bind}

	move := hvlib.Tier3(src, "cluster_vm_move", "Move a clustered virtual machine to another node", 300, manage, "vmName",
		group, hvlib.VMID(), hvlib.VMName(), peer, kind, pair, hvlib.OpID(true))
	move.Operation, move.EndsVM = KindMove, true
	move.Pair = &winmod.PairSpec{Role: winmod.PairSend, Partner: KindReceive, Bind: bind}

	storage := hvlib.Tier2(src, "cluster_vm_move_storage", "Move a clustered virtual machine's storage", 180, manage, "vmName",
		group, hvlib.VMID(), hvlib.VMName(), hvlib.Path("path", true), winmod.Param{Name: "sizeMb", Type: winmod.Int, Min: 0, Max: MaxSizeMb}, hvlib.OpID(true))
	storage.Operation, storage.Reserve, storage.EndsVM = "storage_move", reserveOf, true

	for _, a := range []*winmod.Action{&receive, &move, &storage} {
		a.Decode, a.Wait, a.Invalidates = winmod.Typed[Started](), hvlib.WaitTier3, drops
		a.AuditFromResult = []string{"opId", "state"}
	}
	// A receive only waits. It must not drop its node's read of the cluster: the server decides the move that follows from it.
	receive.Invalidates = []string{"hyperv.tasks"}

	start := hvlib.Change(src, "cluster_role_start", "Start a clustered virtual machine", 180, rbac.PermHyperVOperate, group, hvlib.VMID())
	start.Decode, start.Wait, start.Gated, start.Invalidates = winmod.Typed[RoleStarted](), hvlib.WaitChange, true, drops
	start.AuditFromResult = []string{"state", "ownerNode"}

	// The two ways to stop a role are two actions, so that each is confirmed as the same way of stopping a machine that is
	// not clustered: turning off asks for the step-up.
	operate := rbac.PermHyperVOperate
	how := winmod.Param{Name: "how", Type: winmod.Enum, Required: true, Values: []string{"shutdown", "save"}}
	stop := hvlib.Tier2(src, "cluster_role_stop", "Stop a clustered virtual machine", 240, operate, "vmName", group, hvlib.VMID(), hvlib.VMName(), how)
	stop.Wait = hvlib.WaitChange
	turnOff := hvlib.Tier3(src, "cluster_role_turn_off", "Turn off a clustered virtual machine", 180, operate, "vmName", group, hvlib.VMID(), hvlib.VMName())
	turnOff.Wait = hvlib.WaitTier3
	for _, a := range []*winmod.Action{&stop, &turnOff} {
		a.Decode, a.Gated, a.EndsVM, a.Invalidates = winmod.Typed[RoleStopped](), true, true, drops
		a.AuditFromResult = []string{"state", "ownerNode", "vmState"}
	}

	return []winmod.Action{status, receive, move, storage, start, stop, turnOff}
}

// reserveOf is the space a storage move takes on a cluster shared volume, by the volume's folder
// (C:\ClusterStorage\Volume1) in lower case: every volume is below the system drive, so a drive letter names none.
func reserveOf(params map[string]any) []winmod.Reservation {
	path, _ := params["path"].(string)
	mb, _ := params["sizeMb"].(int64)
	volume := CSVVolume(path)
	if volume == "" || mb <= 0 {
		return nil
	}
	return []winmod.Reservation{{VolumeID: volume, Bytes: mb << 20}}
}

// CSVVolume is the cluster shared volume's folder a path is below, in lower case, or "" when the path is not below one.
func CSVVolume(path string) string {
	parts := strings.Split(strings.ToLower(strings.TrimRight(path, `\`)), `\`)
	if len(parts) < 4 || !strings.HasSuffix(parts[0], ":") || parts[1] != "clusterstorage" || parts[2] == "" {
		return ""
	}
	return strings.Join(parts[:3], `\`)
}
