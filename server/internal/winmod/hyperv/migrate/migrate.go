// Package migrate is the move of a virtual machine between two Hyper-V hosts (ADR-0115 section 3; W3-3a): Hyper-V's shared-nothing live
// migration of a running, saved or turned-off virtual machine with its storage, started as SYSTEM on the source. A move is a pair (section
// 1.2): a receive on the destination that prepares the folder and waits, and a send on the source that Hyper-V carries out as one job. The
// check before it changes nothing.
package migrate

import (
	"embed"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// Action names and operation kinds, for the server's gate (hyperv/migrate_gate.go).
const (
	CheckAction   = "hyperv.vm_migrate_check"
	ReceiveAction = "hyperv.vm_migrate_receive"
	SendAction    = "hyperv.vm_migrate"

	KindReceive = "migrate_receive"
	KindSend    = "migrate_send"

	// ParamDestination is the other host's name as it reported itself (host_trust_status), injected by the server: the source never
	// takes a host name from a request.
	ParamDestination = "_destination"
	// ParamReceive is what the receive recorded on the destination (its folder, the switch each adapter meets there, the space it
	// reserved), injected into the send by the server from the receive's journal.
	ParamReceive = "_receive"
)

// MaxSizeMb bounds what a receive reserves: a whole number of mebibytes (a parameter is at most 2^31-1).
const MaxSizeMb = 1 << 30

// What a move makes stale on either host: the list, the VM's detail, the tasks and the disks.
var drops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vhd_list"}

// Actions are the package's three actions (ADR-0115 sections 3 and 9):
//
//	vm_migrate_check    a read (no confirmation), hyperv.manage, on the source: the VM, both hosts' readiness and Hyper-V's own verdict
//	vm_migrate_receive  tier 3, hyperv.manage, on the destination: operation migrate_receive, the receive half of a pair
//	vm_migrate          tier 3, hyperv.manage, on the source: operation migrate_send, the send half
//
// The two halves carry the VM's name as their typed subject: the person types it once and the console sends it with both. Both bind the
// VM's ID and name and the parent folder on the destination, so a send moves only into the receive it names.
func Actions() []winmod.Action {
	manage := rbac.PermHyperVManage
	peer := winmod.Param{Name: winmod.ParamPeerDeviceID, Type: winmod.GUID, Required: true}
	pair := winmod.Param{Name: winmod.ParamPairOpID, Type: winmod.GUID, Required: true}

	check := hvlib.Read(src, "vm_migrate_check", "Check a move to another host", 300, manage, hvlib.VMID(), hvlib.VMName(), peer, hvlib.Path("path", true))
	check.Gated = true
	check.Decode, check.Wait, check.Guard = winmod.Typed[Checked](), hvlib.WaitChange, hvlib.GuardNotClustered
	check.AuditFromResult = []string{"ready", "destination"}

	receive := hvlib.Tier3(src, "vm_migrate_receive", "Prepare this host to receive a virtual machine", 180, manage, "vmName",
		hvlib.VMID(), hvlib.NewName("vmName"), peer, hvlib.Path("path", true),
		winmod.Param{Name: "sizeMb", Type: winmod.Int, Required: true, Min: 1, Max: MaxSizeMb},
		winmod.Param{Name: "networks", Type: winmod.Text, Max: 2000, Check: checkNetworks},
		pair, hvlib.OpID(true))
	receive.Operation, receive.Reserve = KindReceive, reserveOf
	receive.Pair = &winmod.PairSpec{Role: winmod.PairReceive, Partner: KindSend, Bind: []string{"vmId", "vmName", "path"}}

	send := hvlib.Tier3(src, "vm_migrate", "Move a virtual machine to another host", 300, manage, "vmName",
		hvlib.VMID(), hvlib.VMName(), peer, hvlib.Path("path", true), pair, hvlib.OpID(true))
	send.Operation, send.EndsVM, send.Guard = KindSend, true, hvlib.GuardNotClustered
	send.Pair = &winmod.PairSpec{Role: winmod.PairSend, Partner: KindReceive, Bind: []string{"vmId", "vmName", "path"}}

	for _, a := range []*winmod.Action{&receive, &send} {
		a.Decode, a.Wait, a.Invalidates = winmod.Typed[Started](), hvlib.WaitTier3, drops
		a.AuditFromResult = []string{"opId", "state"}
	}
	return []winmod.Action{check, receive, send}
}

// reserveOf is the space the receive takes on the destination's volume: the size the source's check gave, in mebibytes. The send
// refuses (insufficient_space) when the VM needs more than its receive reserved, so a smaller number moves nothing.
func reserveOf(params map[string]any) []winmod.Reservation {
	path, _ := params["path"].(string)
	mb, _ := params["sizeMb"].(int64)
	return hvlib.ReserveOn(path, mb<<20)
}
