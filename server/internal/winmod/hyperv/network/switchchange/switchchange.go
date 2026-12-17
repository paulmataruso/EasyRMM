// Package switchchange joins the external switch actions of package network (WP-X) to the device-change record (package changes, ADR-0101):
// which actions are writes the gate refuses while a change is open, how a change is kept, put back and read, and how the result of an
// action settles the record. It is a package of its own because package changes imports package jobs, and jobs' tests import Hyper-V's
// actions: package network itself must not import either.
//
// There is one record per computer (device_changes), one way to keep and put back (the hostrun record, through the same three jobs every
// Windows change uses), and one settle path: nothing here settles a change as kept or reverted. Only the keep job, the revert job and the
// status read, which carry the host's own record, do.
package switchchange

import (
	"context"
	"encoding/json"
	"errors"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
)

// ChangeModuleFor describes the module's changes to the changes service: the keep, the revert and the status read are the same three jobs
// every Windows change uses (the hostrun record, which runs Invoke-ChangeKeep under the host's change lock only while the change is armed
// and not due), worded for a switch.
func ChangeModuleFor(perm rbac.Permission) changes.Module {
	job := func(verb, label string) func(changes.Change) jobs.NativeJob {
		return func(ch changes.Change) jobs.NativeJob {
			j := firewall.ControlJob(verb, ch, perm)
			j.Name, j.Verb = label, "change a virtual switch"
			return j
		}
	}
	return changes.Module{
		Name: network.ChangeModule, Perm: perm,
		Keep:   job("keep", "Keep the virtual switch change"),
		Revert: job("revert", "Put the virtual switch change back"),
		Status: job("status", "Read the virtual switch change"),
	}
}

// RegisterChanges tells the device-change record how to keep, put back and read a switch change, which actions are writes, who settles the
// record from the apply's result, and which of this computer's changes the server has settled (the host drops its records of them). Call it
// while the server starts, after the catalog holds the Hyper-V actions and after firewall.RegisterChanges (which registers who reads the
// keep, revert and status jobs of every Windows change).
//
// While a change is open the gate refuses every switch and adapter write (revert_pending): the change record is the block, and no reboot
// hold is taken. The other direction (an open Hyper-V operation forbids a change) is the changes service's blocker, registered by the
// application for all Hyper-V operations.
func RegisterChanges(cs *changes.Service, js *jobs.Service) {
	cs.RegisterWrites(jobs.KindWinmod, network.WriteActions()...)
	cs.RegisterModule(ChangeModuleFor(rbac.PermHyperVManage))
	js.OnWinmodResult(RecordExternal(cs))
	network.SetSettledIDs(func(ctx context.Context, tx pgx.Tx, device uuid.UUID) ([]string, error) {
		return changes.SettledIDs(ctx, tx, device, time.Now())
	})
}

// RecordExternal settles the change of an external action from the action's result: armed when the host armed it and made the change;
// refused when the host turned it down before arming (nothing changed); reverting when it failed after arming and put itself back at
// once. A failure the script could not classify leaves the change armed, and the server reads the host's own record at the deadline.
func RecordExternal(cs *changes.Service) jobs.WinmodResultHook {
	return func(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
		if !network.IsExternal(ev.Action.Name) || ev.Result == nil {
			return nil
		}
		var params struct {
			OpID string `json:"opId"`
		}
		if err := json.Unmarshal(ev.Params, &params); err != nil {
			return nil //nolint:nilerr // a result with no readable change is not this hook's
		}
		opID, err := uuid.Parse(params.OpID)
		if err != nil {
			return nil //nolint:nilerr // likewise
		}
		rec, ok := HostRecordOf(ev.Result, time.Now())
		if !ok {
			return nil
		}
		return settle(ctx, tx, cs, opID, rec)
	}
}

// HostRecordOf is what the server learns of the host's record from an action's result, and whether it settles anything. A result of
// "armed" settles only while the host's deadline has not passed: a result that arrives later was held up on the way, the host has put
// the change back by now, and the server waits for its own status read rather than believe a stale view ("reverted, unconfirmed").
func HostRecordOf(res *winmod.Result, now time.Time) (changes.HostRecord, bool) {
	rec := changes.HostRecord{}
	switch {
	case res.OK:
		var done network.ExternalChanged
		if err := json.Unmarshal(res.Data, &done); err != nil {
			return rec, false // an unreadable answer leaves the change armed; the server reads the host's record at the deadline
		}
		rec.State = changes.HostArmed
		rec.Deadline = parseHostTime(done.Change.DeadlineUTC)
		if rec.Deadline != nil && !rec.Deadline.After(now) {
			return rec, false
		}
		rec.Detail, _ = json.Marshal(done.Change)
	case res.Error != nil && res.Error.Code == "command_failed":
		return rec, false
	case res.Error != nil && res.Error.Code == "change_failed":
		rec.State = changes.HostReverting
	case res.Error != nil && cleanRefusals[res.Error.Code]:
		// a refusal the script makes before it arms anything: nothing was changed
		rec.State = changes.HostRefused
		rec.Detail, _ = json.Marshal(map[string]string{"code": res.Error.Code, "message": res.Error.Message})
	default:
		// Any other outcome (a timeout, a transport error, a Hyper-V error code, a code this table does not know, or "already_started",
		// which says an earlier try of this very change armed the host) may come after the host was armed or changed. It settles nothing:
		// the change stays open, the gate stays shut, and the host's own deadline revert and the server's status read settle it.
		return rec, false
	}
	return rec, true
}

// cleanRefusals are the codes the external scripts answer with only before anything is armed or changed. A code that is not here is
// never read as "nothing changed" (see HostRecordOf).
var cleanRefusals = map[string]bool{
	"adapter_in_use": true, "adapter_missing": true, "clustered_host": true, "exists": true, "invalid_params": true,
	"management_dhcp": true, "management_os_off": true, "management_vlan": true, "nic_teamed": true, "not_external": true,
	"not_found": true, "nothing_to_change": true, "reach_unknown": true, "reached_over_nic": true, "revert_pending": true,
	"revert_unavailable": true, "switch_in_use": true, "switch_missing": true, "switch_renamed": true, "access_denied": true,
}

// settle passes a record on; a result about a change the server does not know is dropped rather than failing the whole report.
func settle(ctx context.Context, tx pgx.Tx, cs *changes.Service, opID uuid.UUID, rec changes.HostRecord) error {
	sub, err := tx.Begin(ctx)
	if err != nil {
		return err
	}
	err = cs.Settle(ctx, sub, opID, rec)
	if err == nil {
		return sub.Commit(ctx)
	}
	if rbErr := sub.Rollback(ctx); rbErr != nil {
		return rbErr
	}
	var refused jobs.RefusedResult
	if errors.As(err, &refused) {
		return nil
	}
	return err
}

func parseHostTime(s string) *time.Time {
	if s == "" {
		return nil
	}
	t, err := time.Parse(time.RFC3339Nano, s)
	if err != nil {
		return nil
	}
	t = t.UTC()
	return &t
}
