// Package storage is ADR-0099's virtual disks work package (WP-ST): the disk files of a host, and a VM's drives. Disk files are found by
// path (hvlib.Path, checked again on the computer), the long writes and jobs go through the failure-safety runner, and nothing that
// any VM, checkpoint, DVD drive or disk chain uses is ever deleted, merged, shrunk or compacted.
package storage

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

// MaxSizeMiB is the largest disk a request may name: 64 TiB, the limit of a VHDX. Sizes are whole mebibytes (the framework's whole numbers stop
// at 2^31, which is below a terabyte in bytes).
const (
	MinSizeMiB = 3
	MaxSizeMiB = 64 * 1024 * 1024
)

var (
	// drop is what every change leaves stale: the disk list, the VM and the tasks. The inventory is never dropped.
	drop = []string{"hyperv.vhd_list", "hyperv.vm_get", "hyperv.tasks"}
	// dropVM is what a change to a VM's drives leaves stale as well: the VM list (its row's disk count and state).
	dropVM = []string{"hyperv.vhd_list", "hyperv.vm_get", "hyperv.vm_list", "hyperv.tasks"}

	diskTypes = []string{"dynamic", "fixed", "differencing"}
)

func sizeParam(name string, required bool) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Int, Required: required, Min: MinSizeMiB, Max: MaxSizeMiB}
}

// ForPath is the path parameter of a disk action: required, a local drive path.
func ForPath(name string) winmod.Param { return hvlib.Path(name, true) }

// Actions are the package's thirteen actions (ADR-0099 section 4, brief WP-ST).
func Actions() []winmod.Action {
	vm := []winmod.Param{hvlib.VMID(), hvlib.VMName()}
	manage, destroy := rbac.PermHyperVManage, rbac.PermHyperVDestroy

	// finish makes a change of the catalog's kind: the stale snapshots it leaves, the cluster guard, the queue time and the audit fields.
	finish := func(a winmod.Action, dropped []string, tier3 bool) winmod.Action {
		a.Guard, a.Invalidates, a.AuditFromResult = hvlib.GuardNotClustered, dropped, []string{"old", "new"}
		a.Wait = hvlib.WaitChange
		if tier3 {
			a.Wait = hvlib.WaitTier3
		}
		return a
	}
	op := func(a winmod.Action, kind string, tier3 bool) winmod.Action {
		a = finish(a, drop, tier3)
		a.Operation, a.Decode = kind, winmod.Typed[Started]()
		return a
	}
	opID := hvlib.OpID(true)

	list := hvlib.Read(src, "vhd_list", "List the virtual disks of a folder", 120, rbac.PermHyperVView, hvlib.Path("path", false))
	list.Decode, list.Freshness, list.CountField = winmod.Typed[DiskList](), time.Minute, "items"

	get := hvlib.Read(src, "vhd_get", "Read a virtual disk", 60, rbac.PermHyperVView, ForPath("path"))
	get.Decode = winmod.Typed[DiskDetail]()

	create := op(hvlib.Change(src, "vhd_create", "Create a virtual disk", 120, manage, ForPath("path"), opID,
		winmod.Param{Name: "type", Type: winmod.Enum, Required: true, Values: diskTypes}, sizeParam("sizeMiB", false), hvlib.Path("parentPath", false)), "write", false)
	create.Check, create.Reserve = checkCreate, reserveCreate

	// sizeMiB is the most the new file can take, as the console read it: the server cannot see the source file, and the reservation is made
	// from the request. The script refuses (size_changed) when the disk needs more than this.
	cp := op(hvlib.Change(src, "vhd_copy", "Copy a virtual disk", 120, manage, ForPath("path"), ForPath("target"), opID, winmod.Param{Name: "sizeMiB", Type: winmod.Int, Required: true, Min: 1, Max: MaxSizeMiB}), "write", false)
	cp.Check, cp.Reserve = checkSourceTarget, reserveTarget

	convert := op(hvlib.Change(src, "vhd_convert", "Convert a virtual disk", 120, manage, ForPath("path"), ForPath("target"), opID,
		winmod.Param{Name: "type", Type: winmod.Enum, Required: true, Values: []string{"dynamic", "fixed"}}, winmod.Param{Name: "sizeMiB", Type: winmod.Int, Required: true, Min: 1, Max: MaxSizeMiB}), "write", false)
	convert.Check, convert.Reserve = checkSourceTarget, reserveTarget

	compact := op(hvlib.Change(src, "vhd_compact", "Compact a virtual disk", 120, manage, ForPath("path"), opID,
		winmod.Param{Name: "mode", Type: winmod.Enum, Required: true, Values: []string{"pretrimmed", "prezeroed"}}), "job", false)

	expand := op(hvlib.Tier2(src, "vhd_expand", "Make a virtual disk larger", 120, manage, "path", ForPath("path"), opID, sizeParam("sizeMiB", true)), "job", false)
	shrink := op(hvlib.Tier3(src, "vhd_shrink", "Make a virtual disk smaller", 120, destroy, "path", ForPath("path"), opID, sizeParam("sizeMiB", true)), "job", true)
	merge := op(hvlib.Tier3(src, "vhd_merge", "Merge a differencing disk into its parent", 120, destroy, "path", ForPath("path"), opID), "job", true)

	del := finish(hvlib.Tier3(src, "vhd_delete", "Delete a virtual disk file", 60, destroy, "path", ForPath("path")), drop, true)
	del.Decode, del.Registered = winmod.Typed[Deleted](), true

	attach := finish(hvlib.Tier2(src, "vm_disk_attach", "Attach a virtual disk to a virtual machine", 120, manage, "vmName", append(append([]winmod.Param{}, vm...), ForPath("path"))...), dropVM, false)
	attach.Decode = winmod.Typed[hvlib.Changed]()
	detach := finish(hvlib.Tier2(src, "vm_disk_detach", "Detach a virtual disk from a virtual machine", 120, manage, "vmName", append(append([]winmod.Param{}, vm...),
		winmod.Param{Name: "controller", Type: winmod.Enum, Required: true, Values: []string{"ide", "scsi"}},
		winmod.Param{Name: "number", Type: winmod.Int, Required: true, Min: 0, Max: 3},
		winmod.Param{Name: "location", Type: winmod.Int, Required: true, Min: 0, Max: 63})...), dropVM, false)
	detach.Decode = winmod.Typed[hvlib.Changed]()
	dvd := finish(hvlib.Change(src, "vm_dvd_set", "Set or eject a DVD image", 60, manage, append(append([]winmod.Param{}, vm...), hvlib.Path("path", false),
		winmod.Param{Name: "number", Type: winmod.Int, Min: 0, Max: 3}, winmod.Param{Name: "location", Type: winmod.Int, Min: 0, Max: 63})...), dropVM, false)
	dvd.Decode = winmod.Typed[hvlib.Changed]()

	return []winmod.Action{list, get, create, cp, convert, compact, expand, shrink, merge, del, attach, detach, dvd}
}
