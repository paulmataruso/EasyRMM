// Package lifecycle is ADR-0099's virtual machine lifecycle: start, save, pause, resume, shut down, restart, turn off, reset and
// delete. Every action finds its VM by ID, refuses a clustered or shielded VM (here from the stored inventory, and again in
// the script), and drops only the VM snapshots the change touches: never the inventory the cluster guard and the alerts read.
package lifecycle

import (
	"embed"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// The snapshots a state change makes stale: the list, the VM's detail and the tasks. The inventory is never dropped.
var drops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"}

// The actions that end the guest's run: shutting it down, restarting, saving, turning it off, resetting and deleting it. The checkpoint
// apply and the move of wave 3 set EndsVM too when they land.
var ends = map[string]bool{"hyperv.vm_shutdown": true, "hyperv.vm_restart": true, "hyperv.vm_save": true, "hyperv.vm_turn_off": true, "hyperv.vm_reset": true, "hyperv.vm_delete": true,
	"hyperv.vm_remove_old_copy": true}

// OldCopyAction removes the old primary's copy of a virtual machine that was failed over to another host while this one was down (ADR-0115
// section 6.2, W3-7b): the server lets it run only when the other host's fresh read shows it holds the virtual machine failed over.
const OldCopyAction = "hyperv.vm_remove_old_copy"

// Actions are the lifecycle's nine actions (ADR-0099 section 4), and the removal of a failed-over virtual machine's old copy (ADR-0115).
//
// Start, save, pause and resume are tier 1; shut down and restart are tier 2 (the VM's name typed); turn off and reset are
// tier 3 with a step-up, for hyperv.operate; delete is tier 3 and needs hyperv.destroy, which a Technician does not hold.
//
// vm_delete also drops the disk, switch and checkpoint lists (vhd_list, switch_list, checkpoint_list).
func Actions() []winmod.Action {
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}
	finish := func(a winmod.Action, tier3 bool) winmod.Action {
		a.Decode, a.Guard, a.Invalidates = winmod.Typed[hvlib.Changed](), hvlib.GuardNotClustered, drops
		// Everything that ends the guest's run is refused while an agent install is open in it (ADR-0104): a start, pause and resume do not.
		a.EndsVM = ends[a.Name]
		a.Wait = hvlib.WaitChange
		if tier3 {
			a.Wait = hvlib.WaitTier3
		}
		return a
	}
	op := rbac.PermHyperVOperate

	start := finish(hvlib.Change(src, "vm_start", "Start a virtual machine", 120, op, vm...), false)
	save := finish(hvlib.Change(src, "vm_save", "Save a virtual machine", 120, op, vm...), false)
	pause := finish(hvlib.Change(src, "vm_pause", "Pause a virtual machine", 60, op, vm...), false)
	resume := finish(hvlib.Change(src, "vm_resume", "Resume a virtual machine", 120, op, vm...), false)
	shutdown := finish(hvlib.Tier2(src, "vm_shutdown", "Shut down a virtual machine", 180, op, "vmName", vm...), false)
	restart := finish(hvlib.Tier2(src, "vm_restart", "Restart a virtual machine", 180, op, "vmName", vm...), false)
	turnOff := finish(hvlib.Tier3(src, "vm_turn_off", "Turn off a virtual machine", 120, op, "vmName", vm...), true)
	reset := finish(hvlib.Tier3(src, "vm_reset", "Reset a virtual machine", 120, op, "vmName", vm...), true)

	del := finish(hvlib.Tier3(src, "vm_delete", "Delete a virtual machine", 600, rbac.PermHyperVDestroy, "vmName",
		append(append([]winmod.Param{}, vm...), winmod.Param{Name: "deleteFiles", Type: winmod.Bool}, hvlib.OpID(false))...), true)
	del.Decode = winmod.Typed[Deleted]()
	// The server sends the registered VM IDs (_registeredVmIds); without them deleteFiles always refuses (contract section 4).
	del.Registered = true
	// A deleted VM leaves the disk, switch and checkpoint lists stale (F1).
	del.Invalidates = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vhd_list", "hyperv.switch_list", "hyperv.checkpoint_list"}

	// The old copy: tier 3, hyperv.destroy, the other host named (peerDeviceId) so the server can see that it holds the virtual machine. Its disks
	// are kept and written down as leftovers; nothing is deleted, so it takes no registered-VM list.
	old := finish(hvlib.Tier3(src, "vm_remove_old_copy", "Remove the old copy of a failed-over virtual machine", 300, rbac.PermHyperVDestroy, "vmName",
		append(append([]winmod.Param{}, vm...), winmod.Param{Name: "peerDeviceId", Type: winmod.GUID, Required: true}, hvlib.OpID(false))...), true)
	old.Decode = winmod.Typed[OldCopyRemoved]()
	old.Gated = true
	old.Invalidates = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vhd_list", "hyperv.checkpoint_list"}
	old.AuditFromResult = []string{"opId"}

	return []winmod.Action{start, save, pause, resume, shutdown, restart, turnOff, reset, del, old}
}
