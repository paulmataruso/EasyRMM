// Package transfer is ADR-0099's export, import and storage move (work package WP-T): a virtual machine or a checkpoint exported to a
// folder, a folder imported as a virtual machine (checked first, in place, with the old ID or a new one), and a virtual machine's files
// moved to another folder of the same computer. Four of the five are operations of the failure-safety layer (contract section 6.6):
// the runner starts Hyper-V's job and watches it, the finished export is staged and then promoted, the import is a sequence with its
// disk-location check, and the move is one atomic step. import_check is an operation of its own that makes, checks and destroys a
// planned virtual machine, writing each step down first.
package transfer

import (
	"embed"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/hvlib"
)

//go:embed scripts/*.ps1
var scriptFS embed.FS

var src = hvlib.Scripts{FS: scriptFS, Pins: pins}

// What a transfer makes stale: the list, the VM's detail and the tasks (the inventory is never dropped). A checkpoint export changes
// only the tasks and the VM's detail.
var (
	drops       = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"}
	importDrops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vhd_list", "hyperv.switch_list"}
	moveDrops   = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vhd_list"}
	ckDrops     = []string{"hyperv.tasks", "hyperv.vm_get", "hyperv.checkpoint_list"}
)

// MaxSizeMb bounds the console's own estimate of what an export or a move writes (a whole number of mebibytes: a parameter is at most
// 2^31-1, so the byte count would not fit).
const MaxSizeMb = 1 << 30

func sizeMb() winmod.Param {
	return winmod.Param{Name: "sizeMb", Type: winmod.Int, Min: 0, Max: MaxSizeMb}
}

// reserveOf is the Reserve entry of an action that writes under params["path"]: the console's estimate in mebibytes on that path's volume.
// The script recomputes the size itself and reserves the larger when it checks the space.
func reserveOf(params map[string]any) []winmod.Reservation {
	path, _ := params["path"].(string)
	var mb int64
	switch n := params["sizeMb"].(type) {
	case int64:
		mb = n
	}
	return hvlib.ReserveOn(path, mb<<20)
}

// importReserve is the space an import with copy takes on the folder it copies into; an import in place writes no file.
func importReserve(params map[string]any) []winmod.Reservation {
	if mode, _ := params["mode"].(string); mode != ModeCopy {
		return nil
	}
	dest, _ := params["destination"].(string)
	mb, _ := params["sizeMb"].(int64)
	return hvlib.ReserveOn(dest, mb<<20)
}

// Actions are the transfer's five actions (ADR-0099 section 4) and the five of the image library (iso.go, WP-I):
//
//	vm_export, checkpoint_export  tier 1, operation "write": the export is staged in a folder of its own and promoted
//	import_check                  tier 0 (no confirmation), operation "check": a planned VM is made, checked and destroyed
//	vm_import                     tier 2 (the VM's name typed), operation "import"; mode copy copies an export from a share first (kind
//	                              import_copy, share.go)
//	vm_export_share               tier 3, operation "write": an export to a share, with a list of its files and their checksums
//	import_share_check            a read: what an export on a share holds
//	vhd_move                      tier 2, operation "storage_move": one disk of a VM to another folder
//	vm_move_storage               tier 2 (the VM's name typed), operation "storage_move"; it ends the guest's run, so it waits for an agent install
//
// All five need hyperv.manage. import_check changes nothing that stays, but a framework operation is a change (it makes a planned VM and
// removes it), so it carries the change flag; its answer is kept an hour, like a read.
func Actions() []winmod.Action {
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}
	manage := rbac.PermHyperVManage

	export := hvlib.Change(src, "vm_export", "Export a virtual machine", 120, manage,
		append(append([]winmod.Param{}, vm...), hvlib.Path("path", true), sizeMb(), createFolder(), hvlib.OpID(true))...)
	export.Operation, export.Reserve, export.Invalidates = "write", reserveOf, drops

	ckExport := hvlib.Change(src, "checkpoint_export", "Export a checkpoint", 120, manage,
		append(append([]winmod.Param{}, vm...), winmod.Param{Name: "checkpointId", Type: winmod.GUID, Required: true}, hvlib.Path("path", true), sizeMb(), createFolder(), hvlib.OpID(true))...)
	ckExport.Operation, ckExport.Reserve, ckExport.Invalidates = "write", reserveOf, ckDrops

	check := hvlib.Change(src, "import_check", "Check a virtual machine before importing it", 300, manage, hvlib.Path("path", true), hvlib.OpID(true))
	check.Operation, check.Keep = "check", hvlib.ReadKeep

	imp := hvlib.Tier2(src, "vm_import", "Import a virtual machine", 180, manage, "vmName",
		winmod.Param{Name: "path", Type: winmod.Text, Required: true, Min: 3, Max: 260, Check: checkImportPath}, hvlib.VMName(),
		winmod.Param{Name: "mode", Type: winmod.Enum, Values: []string{"register", "newId", ModeCopy}},
		winmod.Param{Name: "switchId", Type: winmod.GUID},
		// Only with mode copy (checkImport): the folder to copy into, the computer that serves the share, and whether the ID is kept.
		hvlib.Path("destination", false), shareDevice(false), winmod.Param{Name: "idMode", Type: winmod.Enum, Values: []string{"register", "newId"}},
		sizeMb(), createFolder(), hvlib.OpID(true))
	imp.Operation, imp.Invalidates, imp.Check, imp.Reserve = "import", importDrops, checkImport, importReserve

	move := hvlib.Tier2(src, "vm_move_storage", "Move a virtual machine's storage", 120, manage, "vmName",
		append(append([]winmod.Param{}, vm...), hvlib.Path("path", true), winmod.Param{Name: "scope", Type: winmod.Enum, Values: []string{"all", "config"}}, sizeMb(), hvlib.OpID(true))...)
	move.Operation, move.Reserve, move.Invalidates, move.EndsVM = "storage_move", reserveOf, moveDrops, true

	disk := hvlib.Tier2(src, "vhd_move", "Move a virtual disk to another folder", 120, manage, "vmName", append(append([]winmod.Param{}, vm...),
		winmod.Param{Name: "controller", Type: winmod.Enum, Required: true, Values: []string{"ide", "scsi"}},
		winmod.Param{Name: "number", Type: winmod.Int, Required: true, Min: 0, Max: 3},
		winmod.Param{Name: "location", Type: winmod.Int, Required: true, Min: 0, Max: 63},
		hvlib.Path("diskPath", true), hvlib.Path("path", true), sizeMb(), hvlib.OpID(true))...)
	disk.Operation, disk.Reserve, disk.Invalidates, disk.EndsVM = "storage_move", reserveOf, moveDrops, true

	for _, a := range []*winmod.Action{&export, &ckExport, &imp, &move, &disk} {
		a.Decode, a.Wait = winmod.Typed[Started](), hvlib.WaitChange
		a.AuditFromResult = []string{"opId", "state"}
	}
	check.Decode, check.Wait, check.AuditFromResult = winmod.Typed[Checked](), hvlib.WaitChange, []string{"opId", "name", "id"}
	// A request that names a VM refuses a clustered one before a job exists (the script checks again on the computer).
	for _, a := range []*winmod.Action{&export, &ckExport, &move, &disk} {
		a.Guard = hvlib.GuardNotClustered
	}
	out := append([]winmod.Action{export, ckExport, check, imp, move, disk}, shareActions(vm)...)
	return append(out, isoActions()...)
}
