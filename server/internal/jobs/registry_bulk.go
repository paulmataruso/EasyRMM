package jobs

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Bulk registry changes (ADR-0067 slice 4): one change made on several
// devices, chosen one by one (ADR-0064's rule for named devices: a device that
// cannot take the change refuses the whole job, naming it). Step-up and the
// count typed for every bulk job; no prepare per device, so each run backs up
// first and reports before and after; one registry.change record per
// organization with the device count; one change row per device (each run's
// result is stored as any change's is); Undo on all makes one undo per device.

// bulkWait is how long a bulk change waits for an offline device (ADR-0067).
const bulkWait = time.Hour

// RegistryBulkInput is one change for many devices.
type RegistryBulkInput struct {
	DeviceIDs []uuid.UUID `json:"deviceIds"`
	// Selection, instead of DeviceIDs, chooses an organization, site or device
	// group (ADR-0064, Targets); devices that cannot take the change are left
	// out and counted.
	Selection *Selection       `json:"selection,omitempty"`
	Hive      string           `json:"hive"`
	View      string           `json:"view"`
	Items     []RegistryItemIn `json:"items"`
	// File, instead of Items, is a .reg file (base64) to import on every
	// device: the same file, read once by the server (ADR-0067, Import).
	File string `json:"file,omitempty"`
	// ConfirmCount is the number of devices that will run it, typed by the
	// person.
	ConfirmCount int `json:"confirmCount"`
}

// RegistryBulkRun is what a bulk change answers: the job and its runs.
type RegistryBulkRun struct {
	JobID     uuid.UUID         `json:"jobId"`
	Runs      []RegistryBulkOne `json:"runs"`
	Devices   int               `json:"devices"`
	Items     int               `json:"items"`
	Protected bool              `json:"protected"`
	ExpiresAt time.Time         `json:"expiresAt"`
}

// RegistryBulkOne is one device's run of a bulk change.
type RegistryBulkOne struct {
	RunID    uuid.UUID `json:"runId"`
	DeviceID uuid.UUID `json:"deviceId"`
}

// CreateRegistryBulkChange makes one change on several Windows devices. The
// caller needs registry.edit at each device's site, a session that stepped up,
// and the number of devices typed. A masked value cannot be set in bulk: its
// data would sit in one input for many devices.
func (s *Service) CreateRegistryBulkChange(ctx context.Context, c access.Caller, in RegistryBulkInput) (*RegistryBulkRun, error) {
	f := apperr.Fields{}
	var ids []uuid.UUID
	if in.Selection == nil {
		ids = checkDevices(f, in.DeviceIDs)
	} else {
		f.Check(len(in.DeviceIDs) == 0, "deviceIds", "Choose devices or a selection, not both.")
		if err := in.Selection.valid(); err != nil {
			return nil, err
		}
	}
	if err := f.Err(); err != nil {
		return nil, err
	}
	if in.View == "" {
		in.View = string(registryrules.View64)
	}
	var input agentproto.RegistryInput
	var imp *importAudit
	if in.File != "" {
		// An import stops at the first operation that is not made and puts back
		// what it made (the agent's rollback), on each device.
		if len(in.Items) > 0 {
			return nil, apperr.Invalid("file", "Give a .reg file or the change's items, not both.")
		}
		plan, imported, size, err := importInput(RegistryImportInput{File: in.File, View: in.View})
		if err != nil {
			return nil, err
		}
		input, imp = imported, &importAudit{plan: plan, bytes: size}
	} else {
		items, err := buildItems(in.Items)
		if err != nil {
			return nil, err
		}
		input = agentproto.RegistryInput{V: agentproto.RegistryWriteVersion, Op: agentproto.RegOpChange, Hive: in.Hive, View: in.View, Path: []string{},
			Items: items, Rules: registryrules.Version, StopOnError: false}
		if err := input.Check(); err != nil {
			return nil, apperr.Invalid("input", strings.TrimPrefix(err.Error(), "agentproto: the registry input is not valid: "))
		}
	}
	for _, it := range input.Items {
		if it.Action == agentproto.ActSetValue && it.Name != nil && registryrules.IsMasked(*it.Name, it.Type) {
			return nil, apperr.Invalid("items", "A masked value cannot be set on several devices at once; set it on each device.")
		}
	}
	if r := input.Refused(); r != nil {
		first := input
		for _, it := range input.Items {
			if registryrules.Check(registryrules.Hive(input.Hive), registryrules.View(input.View), it.Path) != nil {
				first.Path = it.Path
				break
			}
		}
		if len(ids) > 0 {
			s.recordRegistryRefusal(ctx, c, ids[0], first, r)
		}
		return nil, apperr.Invalid("path", "Refused by EasyRMM: "+r.Rule+". The registry editor never changes it.")
	}
	why := protectedWhy(input)
	protectedKey := false
	for _, w := range why {
		protectedKey = protectedKey || w != ""
	}
	kind := Kinds[KindRegistryChange]
	sp := &spec{
		kind: KindRegistryChange, name: "Registry change", args: []string{}, timeout: int(kind.Timeout.Seconds()),
		executor: ExecBuiltin, builtin: kind.Builtin, lane: agentproto.LaneQuick, ttl: bulkWait,
	}
	var ts []target
	job, err := s.create(ctx, c, 1, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		if s.stepUp == nil {
			return nil, apperr.Invalid("confirmCount", "Step-up is not available, so a change cannot be made on several devices.")
		}
		if err := s.stepUp.VerifyStepUp(ctx); err != nil {
			return nil, err
		}
		var err error
		if in.Selection != nil {
			ts, err = s.useSelection(ctx, tx, c, *in.Selection, in.ConfirmCount, sp, registryChangeRule())
		} else {
			ts, err = s.targets(ctx, tx, c, ids, registryChangeRule())
		}
		if err != nil {
			return nil, err
		}
		if in.ConfirmCount != len(ts) {
			return nil, apperr.Invalid("confirmCount", fmt.Sprintf("Type %d, the number of devices, to make this change.", len(ts)))
		}
		var names []string
		for _, t := range ts {
			if !devscope.Allowed(t.org) {
				return nil, apperr.Invalid("deviceIds", t.name+" is in an organization that is outside the development scope, where registry changes are not made.")
			}
		}
		tids := make([]uuid.UUID, len(ts))
		for i, t := range ts {
			tids[i] = t.id
		}
		rows, err := tx.Query(ctx, `SELECT d.name FROM job_runs r JOIN jobs j ON j.id = r.job_id JOIN devices d ON d.id = r.device_id
			WHERE j.kind = $1 AND r.device_id = ANY ($2) AND r.status IN ('queued', 'sent', 'running') ORDER BY lower(d.name)`, KindRegistryChange, tids)
		if err != nil {
			return nil, err
		}
		for rows.Next() {
			var n string
			if err := rows.Scan(&n); err != nil {
				rows.Close()
				return nil, err
			}
			names = append(names, n)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return nil, err
		}
		if len(names) > 0 {
			return nil, apperr.Conflict("changes_open", "Wait for the changes already waiting on "+listNames(names)+" to finish.")
		}
		in2 := input
		in2.ProtectedConfirmed = protectedKey // step-up and the count typed confirm it
		body, err := json.Marshal(in2)
		if err != nil {
			return nil, err
		}
		if len(body) > agentproto.MaxInputBytes {
			return nil, apperr.Invalid("input", "The change is too large.")
		}
		sp.input = body
		sp.inserted = func(ctx context.Context, tx pgx.Tx, jobID uuid.UUID, _ time.Time) error {
			return s.recordBulk(ctx, tx, c, jobID, input, imp, why, protectedKey, ts)
		}
		return ts, nil
	})
	if err != nil {
		return nil, err
	}
	out := &RegistryBulkRun{JobID: job.ID, Devices: len(ts), Items: len(input.Items), Protected: protectedKey, ExpiresAt: job.ExpiresAt}
	for _, run := range job.Runs {
		out.Runs = append(out.Runs, RegistryBulkOne{RunID: run.ID, DeviceID: run.DeviceID})
	}
	return out, nil
}

// registryChangeRule is who may change the registry on which devices.
func registryChangeRule() rule {
	kind := Kinds[KindRegistryChange]
	return rule{perm: rbac.PermRegistryEdit, verb: "change the registry", platforms: kind.Platforms, runsOn: "The registry editor runs on",
		requires: kind.needs(), what: "the registry editor", cannot: "change the registry"}
}

// listNames is up to five names, then a count.
func listNames(n []string) string {
	if len(n) > 5 {
		return strings.Join(n[:5], ", ") + fmt.Sprintf(" and %d more devices", len(n)-5)
	}
	return strings.Join(n, ", ")
}

// recordBulk writes registry.change once per organization.
func (s *Service) recordBulk(ctx context.Context, tx pgx.Tx, c access.Caller, job uuid.UUID, in agentproto.RegistryInput, imp *importAudit, why []string, protected bool, ts []target) error {
	perOrg := map[uuid.UUID]int{}
	var order []uuid.UUID
	for _, t := range ts {
		if perOrg[t.org] == 0 {
			order = append(order, t.org)
		}
		perOrg[t.org]++
	}
	for _, org := range order {
		action := "registry.change"
		var d map[string]any
		if imp != nil {
			action, d = "registry.import", imp.details("", in, true)
		} else {
			d = changeAudit(in, why, protected, "")
		}
		delete(d, "device")
		d["bulk"], d["deviceCount"], d["jobId"], d["steppedUp"] = true, perOrg[org], job.String(), true
		if err := s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: org,
			TargetType: "job", TargetID: job.String(), Details: d,
		}); err != nil {
			return err
		}
	}
	return nil
}

// RegistryUndoAllResult is what Undo on all did: one undo per device whose
// change can be undone, and the devices that could not be.
type RegistryUndoAllResult struct {
	Undone  []RegistryBulkOne  `json:"undone"`
	Skipped []RegistryUndoSkip `json:"skipped"`
}

// RegistryUndoSkip is a device whose change was not undone, and why.
type RegistryUndoSkip struct {
	DeviceID uuid.UUID `json:"deviceId"`
	RunID    uuid.UUID `json:"runId"`
	Reason   string    `json:"reason"`
}

// UndoRegistryBulkChange makes an undo for every device of a bulk change, each
// from its own backup and with its own check. It needs step-up, as a bulk
// change does, and the number of devices typed. A device whose change is not undoable (it failed, was already
// undone, its data was removed, or it changed since) is skipped and named.
func (s *Service) UndoRegistryBulkChange(ctx context.Context, c access.Caller, jobID uuid.UUID, confirm int, anyway bool) (*RegistryUndoAllResult, error) {
	if s.stepUp == nil {
		return nil, apperr.Invalid("confirmCount", "Step-up is not available, so a change cannot be undone on several devices.")
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	type runRef struct{ run, device uuid.UUID }
	var runs []runRef
	if err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT r.id, r.device_id FROM job_runs r JOIN jobs j ON j.id = r.job_id
			WHERE j.id = $1 AND j.kind = $2 ORDER BY r.id`, jobID, KindRegistryChange)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var x runRef
			if err := rows.Scan(&x.run, &x.device); err != nil {
				return err
			}
			runs = append(runs, x)
		}
		return rows.Err()
	}); err != nil {
		return nil, err
	}
	if len(runs) == 0 {
		return nil, apperr.NotFound()
	}
	if confirm != len(runs) {
		return nil, apperr.Invalid("confirmCount", fmt.Sprintf("Type %d, the number of devices, to undo the change on all of them.", len(runs)))
	}
	out := &RegistryUndoAllResult{Undone: []RegistryBulkOne{}, Skipped: []RegistryUndoSkip{}}
	for _, x := range runs {
		u, err := s.CreateRegistryUndo(ctx, c, x.run, anyway, "")
		if err != nil {
			var ae *apperr.Error
			if errors.As(err, &ae) || errors.Is(err, apperr.ErrForbidden) || errors.Is(err, apperr.ErrNotFound) {
				out.Skipped = append(out.Skipped, RegistryUndoSkip{DeviceID: x.device, RunID: x.run, Reason: err.Error()})
				continue
			}
			return nil, err
		}
		out.Undone = append(out.Undone, RegistryBulkOne{RunID: u.RunID, DeviceID: x.device})
	}
	return out, nil
}
