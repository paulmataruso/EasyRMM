package firewall

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// A change to a Windows rule that EasyRMM did not add (FW1b, ADR-0101 section 2.4) is armed on the computer before it is made: the
// host saves the rule, a SYSTEM task puts it back after three minutes, and the server keeps the change by itself once the agent has
// shown it is still reachable (a round trip). If the change cut the agent, no keep arrives and the computer reverts it alone.

// ChangeModule is the device_changes module of these changes.
const ChangeModule = "windows_firewall_rule"

// KindChange is the job kind of the keep, revert and status jobs of a Windows change (a native kind, script change_control). The
// hostrun change record is the same for every Windows module, so the firewall wizard (FW3W) sends the same jobs.
const KindChange = jobs.KindWindowsChange

// The foreign actions.
const (
	ActionForeignUpdate = "windows_firewall.foreign_update"
	ActionForeignDelete = "windows_firewall.foreign_delete"
	ActionForeignEnable = "windows_firewall.foreign_enable"
)

// WriteActions are the actions that change a rule or a profile; the device-change gate refuses them while the computer has an open
// change. The foreign ones open a change of their own, and are listed so that the refusal names the open change.
var WriteActions = []string{
	"windows_firewall.rule_create", "windows_firewall.rule_update", "windows_firewall.rule_delete",
	"windows_firewall.rule_enable", "windows_firewall.profile_set",
	ActionForeignUpdate, ActionForeignDelete, ActionForeignEnable,
}

// ForeignChange is what the host says of the change a foreign action armed.
type ForeignChange struct {
	OpID          string `json:"opId"`
	State         string `json:"state"`
	DeadlineUTC   string `json:"deadlineUtc"`
	WindowSeconds int    `json:"windowSeconds"`
}

// ForeignChanged is what a foreign action returns: what was done, and the change that holds it.
type ForeignChanged struct {
	Summary string        `json:"summary"`
	Name    string        `json:"name"`
	RuleID  string        `json:"ruleId"`
	Change  ForeignChange `json:"change"`
}

func foreignChange() *winmod.ChangeSpec {
	return &winmod.ChangeSpec{Module: ChangeModule, RoundTrip: true}
}

// foreignParams are the parameters a foreign action shares: the operation ID the console made, and a window (the default is three
// minutes; the host takes at least 20 seconds, the server at least 60).
func foreignParams() []winmod.Param {
	return []winmod.Param{
		{Name: winmod.ParamOpID, Type: winmod.GUID, Required: true},
		{Name: winmod.ParamWindow, Type: winmod.Int, Min: changes.MinWindow, Max: changes.MaxWindow},
	}
}

func checkForeignUpdate(params map[string]any) error {
	rest := make(map[string]any, len(params))
	for k, v := range params {
		if k != winmod.ParamOpID && k != winmod.ParamWindow {
			rest[k] = v
		}
	}
	return checkUpdate(rest)
}

// foreignActions are the three actions that change a rule EasyRMM did not add. Each is a change: the server records it, the
// host arms the revert, and a rule EasyRMM added is refused (it is changed with the plain action).
func foreignActions() []winmod.Action {
	base := func(name, label string) winmod.Action {
		return winmod.Action{
			Module: modules.WindowsFirewall,
			Name:   name, Label: label, Version: 1,
			Script: script(strings.TrimPrefix(name, "windows_firewall.")), ScriptSHA256: pins[strings.TrimPrefix(name, "windows_firewall.")],
			Permission: rbac.PermDeviceConfigure, Timeout: 180, Changes: true, Confirm: true,
			Subject: "displayName", Change: foreignChange(),
			Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[ForeignChanged](),
			Prepare: prepareForeign,
		}
	}
	update := base(ActionForeignUpdate, "Change a rule EasyRMM did not add")
	update.Check = checkForeignUpdate
	update.Params = append(ruleParams(false), foreignParams()...)
	del := base(ActionForeignDelete, "Delete a rule EasyRMM did not add")
	del.Params = append([]winmod.Param{
		text("displayName", true, 256, NamePattern),
		text("ruleId", false, 256, RuleIDPattern),
		{Name: "allowSessionCut", Type: winmod.Bool},
	}, foreignParams()...)
	enable := base(ActionForeignEnable, "Turn a rule EasyRMM did not add on or off")
	enable.Params = append([]winmod.Param{
		text("displayName", true, 256, NamePattern),
		text("ruleId", false, 256, RuleIDPattern),
		{Name: "enabled", Type: winmod.Bool, Required: true},
		{Name: "allowSessionCut", Type: winmod.Bool},
	}, foreignParams()...)
	return []winmod.Action{update, del, enable}
}

// prepareForeign adds the changes of this computer the server has settled (the server-only parameter _clean): the computer drops its
// records of them when it arms this one, so that kept and reverted entries do not pile up in its registry.
func prepareForeign(ctx context.Context, tx pgx.Tx, req winmod.PrepareRequest) (*winmod.Prepared, error) {
	ids, err := changes.SettledIDs(ctx, tx, req.Device.ID, time.Now())
	if err != nil {
		return nil, err
	}
	return &winmod.Prepared{Inject: map[string]any{"_clean": ids}}, nil
}

// ControlScript is the text of the keep, revert and status jobs (script change_control, pinned in pins.go).
func ControlScript() string { return script("change_control") }

// ControlJob builds the keep, revert or status job of a change. The script reads its verb and operation ID from standard input
// like every catalog script, so the job carries a line in front of it that gives it exactly that (both are checked again on the
// computer).
//
// perm is what the person who changes this kind of change needs (a policy change is a hardening change, a rule change a configuration one).
func ControlJob(verb string, ch changes.Change, perm rbac.Permission) jobs.NativeJob {
	in, err := json.Marshal(map[string]string{"verb": verb, "opId": ch.ID.String()})
	if err != nil {
		panic(err) // two strings
	}
	label := map[string]string{"keep": "Keep the firewall change", "revert": "Put the firewall change back", "status": "Read the firewall change"}[verb]
	payload, _ := json.Marshal(map[string]string{"verb": verb, "opId": ch.ID.String()})
	return jobs.NativeJob{
		Kind: KindChange, Name: label, Shell: agentproto.ShellPowerShell,
		Body:    "[Console]::SetIn((New-Object System.IO.StringReader('" + strings.ReplaceAll(string(in), "'", "''") + "')))\n" + ControlScript(),
		Timeout: 120, Payload: payload, Perm: perm, Verb: "change the firewall", Platform: "windows",
		AuditAction: "device.windows_change." + verb, Details: map[string]any{"verb": verb, "opId": ch.ID.String(), "module": ch.Module},
	}
}

// RegisterChanges tells the device-change record how to keep, put back and read a foreign-rule change, which actions are writes,
// and who settles the record from the results. Call it while the server starts, after the catalog holds Actions().
func RegisterChanges(cs *changes.Service, js *jobs.Service) {
	cs.RegisterWrites(jobs.KindWinmod, WriteActions...)
	cs.RegisterModule(ChangeModuleFor(ChangeModule, rbac.PermDeviceConfigure))
	js.RegisterNative(KindChange, RecordControl(cs))
	js.OnWinmodResult(RecordForeign(cs))
}

// ChangeModuleFor describes a Windows module whose changes the hostrun record holds: the same three jobs serve all of them (the
// rule changes here and the firewall wizard's policy and undo), so a change is kept, put back and read in one way.
func ChangeModuleFor(name string, perm rbac.Permission) changes.Module {
	return changes.Module{
		Name: name, Perm: perm,
		Keep:   func(ch changes.Change) jobs.NativeJob { return ControlJob("keep", ch, perm) },
		Revert: func(ch changes.Change) jobs.NativeJob { return ControlJob("revert", ch, perm) },
		Status: func(ch changes.Change) jobs.NativeJob { return ControlJob("status", ch, perm) },
	}
}

func isForeign(action string) bool {
	return action == ActionForeignUpdate || action == ActionForeignDelete || action == ActionForeignEnable
}

// RecordForeign settles the change of a foreign action from the action's result: armed when the host armed it and made the change;
// refused when the host turned it down before arming (nothing changed); reverting when it failed after arming and put itself back.
// A failure the script could not classify leaves the change armed, and the server reads the host's own record at the deadline.
func RecordForeign(cs *changes.Service) jobs.WinmodResultHook {
	return func(ctx context.Context, tx pgx.Tx, ev jobs.WinmodResultEvent) error {
		if !isForeign(ev.Action.Name) || ev.Result == nil {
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
		rec := changes.HostRecord{}
		switch {
		case ev.Result.OK:
			var done ForeignChanged
			if err := json.Unmarshal(ev.Result.Data, &done); err != nil {
				return nil //nolint:nilerr // an unreadable answer leaves the change armed; the server reads the host's record at the deadline
			}
			rec.State = changes.HostArmed
			rec.Deadline = parseHostTime(done.Change.DeadlineUTC)
			rec.Detail, _ = json.Marshal(done.Change)
		case ev.Result.Error != nil && ev.Result.Error.Code == "command_failed":
			return nil
		case ev.Result.Error != nil && ev.Result.Error.Code == "change_failed":
			rec.State = changes.HostReverting
		default:
			rec.State = changes.HostRefused
			if ev.Result.Error != nil {
				rec.Detail, _ = json.Marshal(map[string]string{"code": ev.Result.Error.Code, "message": ev.Result.Error.Message})
			}
		}
		return settle(ctx, tx, cs, opID, rec)
	}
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

// controlResult is the data of a change_control result.
type controlResult struct {
	Verb        string `json:"verb"`
	OpID        string `json:"opId"`
	Code        string `json:"code"`
	Reason      string `json:"reason"`
	State       string `json:"state"`
	DeadlineUTC string `json:"deadlineUtc"`
	// Kind and Saved are what the host's record keeps of the change (the wizard's policy names its kind and what it saved): the
	// server keeps them with the kept change, because the computer drops its record soon after a keep.
	Kind  string          `json:"kind"`
	Saved json.RawMessage `json:"saved"`
}

// ParseControl reads the last line of a change_control job's output.
func ParseControl(stdout string) (controlResult, error) {
	lines := strings.Split(strings.TrimRight(stdout, "\r\n \t"), "\n")
	body, ok := strings.CutPrefix(strings.TrimSpace(lines[len(lines)-1]), winmod.ResultPrefix)
	if !ok {
		return controlResult{}, winmod.ErrResultShape
	}
	var env struct {
		OK    bool            `json:"ok"`
		Data  json.RawMessage `json:"data"`
		Error *struct {
			Code string `json:"code"`
		} `json:"error"`
	}
	if err := json.Unmarshal([]byte(body), &env); err != nil {
		return controlResult{}, winmod.ErrResultShape
	}
	if !env.OK {
		code := "unknown"
		if env.Error != nil {
			code = env.Error.Code
		}
		return controlResult{}, errors.New(code)
	}
	var r controlResult
	if err := json.Unmarshal(env.Data, &r); err != nil {
		return controlResult{}, winmod.ErrResultShape
	}
	return r, nil
}

// HostState turns what the host answered into the state the server settles the change as.
func (r controlResult) HostState() string {
	switch r.Code {
	case "already_reverted":
		return changes.HostAlreadyReverted
	case "revert_due", "reverting":
		return changes.HostReverting
	}
	switch r.State {
	case "armed":
		return changes.HostArmed
	case "kept":
		return changes.HostKept
	case "reverting":
		return changes.HostReverting
	case "reverted":
		return changes.HostReverted
	case "revert_failed":
		return changes.HostRevertFailed
	}
	return changes.HostUnknown
}

// RecordControl reads the result of a keep, revert or status job into the device-change record.
func RecordControl(cs *changes.Service) jobs.NativeRecorder {
	return func(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
		var payload struct {
			OpID string `json:"opId"`
		}
		if err := json.Unmarshal(r.Payload, &payload); err != nil {
			return jobs.RefusedResult("the change is not named")
		}
		opID, err := uuid.Parse(payload.OpID)
		if err != nil {
			return jobs.RefusedResult("the change is not named")
		}
		res, err := ParseControl(r.Stdout)
		if err != nil {
			return jobs.RefusedResult("the computer's answer about the change could not be read (" + err.Error() + ")")
		}
		detail, _ := json.Marshal(struct {
			Verb   string          `json:"verb"`
			Code   string          `json:"code"`
			Reason string          `json:"reason"`
			State  string          `json:"state"`
			Kind   string          `json:"kind,omitempty"`
			Saved  json.RawMessage `json:"saved,omitempty"`
		}{res.Verb, res.Code, res.Reason, res.State, res.Kind, nullToEmpty(res.Saved)})
		state := res.HostState()
		if err := cs.Settle(ctx, tx, opID, changes.HostRecord{State: state, Deadline: parseHostTime(res.DeadlineUTC), Detail: detail}); err != nil {
			return err
		}
		if state == changes.HostKept && res.Kind == KindUndo {
			// A kept undo means the policy it took away is undone: the computer's record of the undo names that policy.
			var saved struct {
				Undoes string `json:"undoes"`
			}
			if json.Unmarshal(res.Saved, &saved) == nil {
				if id, err := uuid.Parse(saved.Undoes); err == nil {
					return cs.MarkUndone(ctx, tx, id)
				}
			}
		}
		return nil
	}
}

// KindUndo is the kind the wizard's undo gives its change record (see the policy package's scripts).
const KindUndo = "undo"

// nullToEmpty drops a JSON null, so the stored record does not carry a "saved": null.
func nullToEmpty(b json.RawMessage) json.RawMessage {
	if string(b) == "null" {
		return nil
	}
	return b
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
