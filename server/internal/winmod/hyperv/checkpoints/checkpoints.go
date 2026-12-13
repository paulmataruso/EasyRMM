// Package checkpoints is ADR-0099's checkpoints work package (WP-CK): list, create, rename, delete and apply. Create and delete are one
// VMMS job each that the runner starts and reads by ID (kind job); apply is the sequence save-current, turn off, apply (kind apply). Every
// checkpoint is found by its ID: names repeat.
package checkpoints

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

// Operation kinds (contract section 6.6): create and delete are the one-step "job", apply is "apply".
const (
	KindJob   = "job"
	KindApply = "apply"
)

// The snapshots a checkpoint change makes stale: the tree, the VM's detail and list (the checkpoint count) and the tasks.
var drops = []string{"hyperv.checkpoint_list", "hyperv.vm_get", "hyperv.vm_list", "hyperv.tasks"}

func checkpointID() winmod.Param {
	return winmod.Param{Name: "checkpointId", Type: winmod.GUID, Required: true}
}

// checkpointName is the confirmation's subject: the checkpoint's current name, which the script compares and refuses checkpoint_renamed
// when it changed. Hyper-V's own default names hold colons and slashes, so only the length is limited.
func checkpointName() winmod.Param {
	return winmod.Param{Name: "checkpointName", Type: winmod.Text, Required: true, Min: 1, Max: 300}
}

// Actions are the five checkpoint actions (ADR-0099 section 4).
func Actions() []winmod.Action {
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}
	with := func(extra ...winmod.Param) []winmod.Param { return append(append([]winmod.Param{}, vm...), extra...) }
	finish := func(a winmod.Action, tier3 bool) winmod.Action {
		a.Guard, a.Invalidates = hvlib.GuardNotClustered, drops
		a.Wait = hvlib.WaitChange
		if tier3 {
			a.Wait = hvlib.WaitTier3
		}
		return a
	}
	optional := hvlib.NewName("name")
	optional.Required = false

	list := hvlib.Read(src, "checkpoint_list", "List the checkpoints of a virtual machine", 120, rbac.PermHyperVView, hvlib.VMID())
	list.Decode, list.Freshness = winmod.Typed[List](), time.Minute

	create := finish(hvlib.Change(src, "checkpoint_create", "Create a checkpoint", 120, rbac.PermHyperVOperate, with(optional, hvlib.OpID(true))...), false)
	create.Decode, create.Operation, create.AuditFromResult = winmod.Typed[StartResult](), KindJob, []string{"opId"}

	rename := finish(hvlib.Change(src, "checkpoint_rename", "Rename a checkpoint", 60, rbac.PermHyperVOperate, with(checkpointID(), hvlib.NewName("newName"))...), false)
	rename.Decode, rename.AuditFromResult = winmod.Typed[hvlib.Changed](), []string{"old", "new"}

	del := finish(hvlib.Tier3(src, "checkpoint_delete", "Delete a checkpoint", 120, rbac.PermHyperVDestroy, "checkpointName",
		with(checkpointID(), checkpointName(), winmod.Param{Name: "subtree", Type: winmod.Bool}, hvlib.OpID(true))...), true)
	del.Decode, del.Operation, del.AuditFromResult = winmod.Typed[StartResult](), KindJob, []string{"opId"}

	apply := finish(hvlib.Tier3(src, "checkpoint_apply", "Go back to a checkpoint", 180, rbac.PermHyperVDestroy, "checkpointName",
		with(checkpointID(), checkpointName(), winmod.Param{Name: "saveCurrent", Type: winmod.Bool}, hvlib.OpID(true))...), true)
	apply.Decode, apply.Operation, apply.AuditFromResult, apply.EndsVM = winmod.Typed[StartResult](), KindApply, []string{"opId"}, true

	return []winmod.Action{list, create, rename, del, apply}
}
