// Package ops is ADR-0099's failure safety on the host (section 1b): the nine operations actions that read and change the journal, the
// holds and the runner (docs/notes/hyperv-safety-contract.md section 7). The runner and the journal helpers are in runner/ and in hvlib's
// src/lib.txt; gen.sh builds the runner's text and gives it to the scripts that arm it.
package ops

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

// The snapshots an operations change makes stale. The inventory and the status are never dropped.
var drops = []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks", "hyperv.vhd_list"}

const guidText = `[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}`

var (
	// idList is up to 50 operation IDs, comma-separated (a parameter is one value, never a list).
	idList = regexp.MustCompile(`^` + guidText + `(,` + guidText + `){0,49}$`)
	// itemList is up to 50 "<opId>:<outputIndex>" pairs, comma-separated.
	itemList = regexp.MustCompile(`^` + guidText + `:[0-9]{1,4}(,` + guidText + `:[0-9]{1,4}){0,49}$`)
	// jobID is a job's InstanceID as Hyper-V writes it.
	jobID = regexp.MustCompile(`^[A-Za-z0-9:{}-]{1,100}$`)
)

// Actions are the ten operations actions (ADR-0099 section 4, "Operations", and ADR-0115 section 1.2 for op_pair_end).
//
// op_status is a read, kept 30 seconds and read every hour; it changes nothing. Resume is tier 2; Roll back, Close, Release hold and
// Delete leftovers are tier 3 (typed confirmation and a step-up). job_cancel is declared tier 2: the server raises it to a step-up for a
// job that no record of this computer names (tier 3 there, ADR-0099 section 1b.2). The host refuses what may not be canceled whatever the
// tier. Each change carries the record's epoch and gets stale_request when it is not the journal's.
//
// Each change of a record is a control (winmod.Action.Control), so the server's gate checks it against the record, in the job's
// transaction, before the job exists; Roll back, the leftovers list and Delete leftovers get the server's list of VM IDs (Registered).
// op_pair_end is tier 1: it starts or deletes nothing, it ends the wait of a receive whose move cannot arrive (the gate says who may).
func Actions() []winmod.Action {
	status := hvlib.Read(src, "op_status", "Read the operations of this host", 60, rbac.PermHyperVView,
		winmod.Param{Name: "opIds", Type: winmod.Text, Max: 1850, Pattern: idList})
	status.Decode, status.Freshness, status.Schedule = winmod.Typed[Status](), 30*time.Second, time.Hour

	repair := hvlib.DeviceSubject(hvlib.Tier2(src, "runner_repair", "Repair the Hyper-V runner", 60, rbac.PermHyperVManage, "device", hvlib.Device()))
	repair.Decode, repair.Wait = winmod.Typed[Repaired](), hvlib.WaitChange

	cancel := hvlib.Tier2(src, "job_cancel", "Cancel a Hyper-V job", 60, rbac.PermHyperVManage, "jobId",
		winmod.Param{Name: "jobId", Type: winmod.Text, Required: true, Min: 1, Max: 100, Pattern: jobID}, hvlib.OpID(false), hvlib.Epoch(false))
	cancel.Decode, cancel.Wait, cancel.Invalidates, cancel.Control = winmod.Typed[Canceled](), hvlib.WaitChange, drops, winmod.ControlJobCancel

	resume := hvlib.Tier2(src, "op_resume", "Resume an interrupted operation", 60, rbac.PermHyperVManage, "vmName",
		hvlib.OpID(true), hvlib.Epoch(true), hvlib.VMName())
	resume.Decode, resume.Wait, resume.Invalidates, resume.Control = winmod.Typed[Resumed](), hvlib.WaitChange, drops, winmod.ControlResume

	rollback := hvlib.Tier3(src, "op_rollback", "Roll back an interrupted operation", 60, rbac.PermHyperVDestroy, "vmName",
		hvlib.OpID(true), hvlib.Epoch(true), hvlib.VMName())
	rollback.Decode, rollback.Wait, rollback.Invalidates = winmod.Typed[RolledBack](), hvlib.WaitTier3, drops
	rollback.Control, rollback.Registered = winmod.ControlRollback, true

	closeOp := hvlib.Tier3(src, "op_close", "Close an operation", 60, rbac.PermHyperVDestroy, "vmName",
		hvlib.OpID(true), hvlib.Epoch(true), hvlib.VMName(), winmod.Param{Name: "housekeeping", Type: winmod.Bool})
	closeOp.Decode, closeOp.Wait, closeOp.Invalidates, closeOp.Control = winmod.Typed[Closed](), hvlib.WaitTier3, drops, winmod.ControlClose

	release := hvlib.DeviceSubject(hvlib.Tier3(src, "hold_release", "Release the restart hold of an operation", 60, rbac.PermHyperVManage, "device",
		hvlib.Device(), hvlib.OpID(true)))
	release.Decode, release.Wait, release.Control = winmod.Typed[Released](), hvlib.WaitTier3, winmod.ControlHoldRelease

	pairEnd := hvlib.Change(src, "op_pair_end", "Release the destination of a move", 60, rbac.PermHyperVManage, hvlib.OpID(true), hvlib.Epoch(true))
	pairEnd.Decode, pairEnd.Wait, pairEnd.Invalidates, pairEnd.Control = winmod.Typed[PairEnded](), hvlib.WaitChange, drops, winmod.ControlPairEnd

	list := hvlib.Read(src, "leftovers_list", "List leftovers of operations", 120, rbac.PermHyperVView)
	list.Decode, list.CountField, list.Registered = winmod.Typed[LeftoverList](), "leftovers", true

	// The subject is the computer: leftovers belong to no one VM, and the console asks for the computer's name to confirm.
	del := hvlib.DeviceSubject(hvlib.Tier3(src, "leftovers_delete", "Delete leftovers of operations", 600, rbac.PermHyperVDestroy, "device",
		hvlib.OpID(true), hvlib.Device(), winmod.Param{Name: "items", Type: winmod.Text, Required: true, Min: 38, Max: 2100, Pattern: itemList}))
	del.Decode, del.Wait, del.Invalidates, del.Registered = winmod.Typed[LeftoversDeleted](), hvlib.WaitTier3, drops, true

	return []winmod.Action{status, repair, cancel, resume, rollback, closeOp, release, pairEnd, list, del}
}
