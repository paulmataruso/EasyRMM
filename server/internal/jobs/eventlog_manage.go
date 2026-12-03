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
	"github.com/paulmataruso/easyrmm/internal/eventrules"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/devscope"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Event log management (ADR-0068, slices 4 and 6): a channel's size, retention
// and on/off setting, undo, and clearing a log. Every change needs a
// step-up; a clear needs the device's and the log's names typed and is saved
// to a backup on the computer first; the Security log has permissions of its
// own and only ever overwrites as needed.

// EventlogManageRequest asks for one change of a channel.
type EventlogManageRequest struct {
	DeviceID uuid.UUID `json:"-"`
	// Op is configure, undo or clear.
	Op      string `json:"op"`
	Channel string `json:"channel"`
	// Setting is what configure changes; an undo takes its values from the
	// run it undoes.
	Setting *eventrules.Setting `json:"setting"`
	// PreviousRunID is the configure an undo puts back.
	PreviousRunID *uuid.UUID `json:"previousRunId"`
	// Agreed says the person read the warnings the console showed.
	Agreed bool `json:"agreed"`
	// TypedDevice and TypedChannel are the names a clear, and a change of the
	// Security log's size, ask to be typed.
	TypedDevice  string `json:"typedDevice"`
	TypedChannel string `json:"typedChannel"`
}

func isSecurityChannel(name string) bool { return eventrules.EqualFold(name, "Security") }

// manageAudit is what the record of a change holds: where and what, with no
// event in it.
func manageAudit(op, channel string, s *eventrules.Setting, typed bool) map[string]any {
	d := map[string]any{"operation": op, "channel": channel, "steppedUp": true, "warningsShown": true, "typedConfirmationMatched": typed}
	if s != nil {
		set := map[string]any{}
		if s.MaxSize != nil {
			set["maxSize"] = *s.MaxSize
		}
		if s.Mode != "" {
			set["mode"] = s.Mode
		}
		if s.Enabled != nil {
			set["enabled"] = *s.Enabled
		}
		d["setting"] = set
	}
	return d
}

// undoSetting is the setting that puts back what a finished configure
// changed: its before values, from its stored result.
func (s *Service) undoSetting(ctx context.Context, c access.Caller, device uuid.UUID, channel string, prev uuid.UUID) (*eventrules.Setting, error) {
	var dev uuid.UUID
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT device_id FROM job_runs WHERE id = $1`, prev).Scan(&dev)
	})
	if errors.Is(err, pgx.ErrNoRows) || err == nil && dev != device {
		return nil, apperr.Invalid("previousRunId", "That change was not made on this computer.")
	}
	if err != nil {
		return nil, err
	}
	v, err := s.ReadEventlogResult(ctx, c, prev)
	if err != nil {
		return nil, err
	}
	if v.Kind != KindEventlogManage || v.Change == nil || !v.Change.Applied || !eventrules.EqualFold(v.Change.Channel, channel) ||
		v.Op != eventrules.OpConfigure && v.Op != eventrules.OpUndo {
		return nil, apperr.Conflict("nothing_to_undo", "That run did not change this log, so there is nothing to put back.")
	}
	b := v.Change.Before
	set := &eventrules.Setting{MaxSize: &b.MaxSize, Enabled: &b.Enabled}
	if b.Mode != "" {
		set.Mode = b.Mode
	}
	return set, nil
}

// CreateEventlogManage starts one change of a Windows event log. The person
// needs eventlog.manage at the device's site, or eventlog.clear_security for
// the Security log (organization-wide grants only), a recent step-up, and for
// a clear the names of the computer and the log typed. The Security log is only
// ever set to overwrite as needed.
func (s *Service) CreateEventlogManage(ctx context.Context, c access.Caller, req EventlogManageRequest) (*EventlogRun, error) {
	switch req.Op {
	case eventrules.OpConfigure, eventrules.OpUndo, eventrules.OpClear:
	default:
		return nil, apperr.Invalid("op", "Use configure, undo or clear.")
	}
	if err := eventrules.ValidChannel(req.Channel); err != nil {
		return nil, apperr.Invalid("channel", "The log's name is not valid.")
	}
	var org, site uuid.UUID
	var devName string
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id, name FROM devices WHERE id = $1`, req.DeviceID).Scan(&org, &site, &devName)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.Invalid("deviceIds", "The device does not exist or is not visible to you.")
	}
	if err != nil {
		return nil, err
	}
	security := isSecurityChannel(req.Channel)
	perm := rbac.PermEventlogManage
	if security {
		perm = rbac.PermEventlogClearSecurity
	}
	if !c.IsSystem() && !c.Can(perm, rbac.Org(org)) && !c.Can(perm, rbac.Site(org, site)) {
		return nil, apperr.Forbidden()
	}
	f := apperr.Fields{}
	f.Check(req.Agreed, "agreed", "Confirm that you have read what this change does.")
	setting := req.Setting
	switch req.Op {
	case eventrules.OpUndo:
		if req.PreviousRunID == nil {
			return nil, apperr.Invalid("previousRunId", "Say which change to put back.")
		}
		if setting, err = s.undoSetting(ctx, c, req.DeviceID, req.Channel, *req.PreviousRunID); err != nil {
			return nil, err
		}
	case eventrules.OpConfigure:
		if setting == nil {
			return nil, apperr.Invalid("setting", "Say what to change.")
		}
		cp := *setting
		if cp.MaxSize != nil {
			n := eventrules.RoundSize(*cp.MaxSize)
			cp.MaxSize = &n
		}
		setting = &cp
	case eventrules.OpClear:
		setting = nil
	}
	if setting != nil {
		if err := setting.CheckFor(req.Op); err != nil {
			return nil, apperr.Invalid("setting", strings.TrimPrefix(err.Error(), "eventrules: the event log input is not valid: "))
		}
		if security && (setting.Mode == eventrules.ModeArchive || setting.Mode == eventrules.ModeKeep) {
			return nil, apperr.Invalid("setting", "The Security log is only set to overwrite events as needed.")
		}
	}
	// Names typed: a clear, and any change of the Security log's size, which
	// is treated as a clear since a smaller log overwrites its oldest events.
	needTyped := req.Op == eventrules.OpClear || security && setting != nil && setting.MaxSize != nil
	typed := false
	if needTyped {
		f.Check(strings.EqualFold(strings.TrimSpace(req.TypedDevice), devName), "typedDevice", "Type the computer's name to confirm.")
		f.Check(strings.EqualFold(strings.TrimSpace(req.TypedChannel), req.Channel), "typedChannel", "Type the log's name to confirm.")
		typed = true
	}
	if err := f.Err(); err != nil {
		return nil, err
	}
	if s.stepUp == nil {
		return nil, apperr.Conflict("step_up_required", "Changing a log needs step-up authentication, which is not available here.")
	}
	if err := s.stepUp.VerifyStepUp(ctx); err != nil {
		return nil, err
	}
	in := eventrules.Input{V: eventrules.ManageVersion, Op: req.Op, Rules: eventrules.Version, Channels: []string{req.Channel},
		Setting: setting, Confirmed: needTyped && req.Op != eventrules.OpClear}
	if err := in.Check(); err != nil {
		return nil, apperr.Invalid("input", strings.TrimPrefix(err.Error(), "eventrules: the event log input is not valid: "))
	}
	body, err := json.Marshal(in)
	if err != nil {
		return nil, err
	}
	kind := Kinds[KindEventlogManage]
	sp := &spec{
		kind: KindEventlogManage, name: "Event log: " + req.Op + " " + req.Channel, args: []string{}, timeout: int(kind.Timeout.Seconds()),
		executor: ExecBuiltin, builtin: kind.Builtin, lane: agentproto.LaneQuick, input: body, ttl: kind.WaitDefault,
		auditAction: kind.AuditAction, details: manageAudit(req.Op, req.Channel, setting, typed),
	}
	if req.Op == eventrules.OpClear {
		// A clear saves the log first, which can take minutes: the normal lane.
		sp.auditAction, sp.lane, sp.timeout = "eventlog.clear", "", int((10 * time.Minute).Seconds())
	}
	r := rule{perm: perm, verb: "change event logs", platforms: kind.Platforms, runsOn: "Event log changes run on",
		requires: kind.needs(), what: "event log changes", cannot: "change event logs"}
	ids := []uuid.UUID{req.DeviceID}
	job, err := s.create(ctx, c, ids, 1, sp, func(ctx context.Context, tx pgx.Tx) ([]target, error) {
		ts, err := s.targets(ctx, tx, c, ids, r)
		if err != nil {
			return nil, err
		}
		for _, t := range ts {
			if !devscope.Allowed(t.org) {
				return nil, apperr.Invalid("deviceIds", t.name+" is in an organization that is outside the development scope, where changes are not made.")
			}
		}
		// The change lock: one change at a time on a computer.
		var open int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM job_runs r JOIN jobs j ON j.id = r.job_id
			WHERE j.kind = $1 AND r.device_id = $2 AND r.status IN ('queued', 'sent', 'running') AND r.cancel_requested_at IS NULL`,
			KindEventlogManage, req.DeviceID).Scan(&open); err != nil {
			return nil, err
		}
		if open > 0 {
			return nil, apperr.Conflict("change_open", "Another change to the event logs of "+devName+" is still under way.")
		}
		return ts, nil
	})
	if err != nil {
		return nil, err
	}
	if len(job.Runs) != 1 {
		return nil, fmt.Errorf("jobs: an event log change has %d runs", len(job.Runs))
	}
	return &EventlogRun{JobID: job.ID, RunID: job.Runs[0].ID, Op: req.Op, ExpiresAt: job.ExpiresAt}, nil
}

// storeEventlogManageResult checks a change's result against its input and
// keeps it, and writes the record of what happened: the values before and
// after, or the backup's name and hash.
func (s *Service) storeEventlogManageResult(ctx context.Context, tx pgx.Tx, run uuid.UUID, input []byte, raw []byte, fail func(string) (bool, error)) (bool, error) {
	const bad = "The agent's result was not valid, so it was not kept."
	res, err := eventrules.ParseLines(agentproto.SplitResultLines(raw))
	if err != nil {
		return fail(bad)
	}
	inp, err := eventrules.DecodeInput(input)
	if err != nil {
		return false, fmt.Errorf("jobs: the stored input of run %s does not decode: %w", run, err)
	}
	if _, err := eventrules.CheckResult(inp, res, s.now()); err != nil {
		return fail("The agent's result did not match the request, so it was not kept: " + err.Error() + ".")
	}
	// A clear's backup, when it came, is kept for download.
	if why, err := s.attachRunFiles(ctx, tx, run, res.Files); err != nil {
		return true, err
	} else if why != "" {
		return fail(why)
	}
	lines, err := res.Lines()
	if err != nil {
		return true, err
	}
	doc, err := json.Marshal(lines)
	if err != nil {
		return true, err
	}
	if _, err := tx.Exec(ctx, `UPDATE job_runs SET result = $2, result_stored_at = now(), result_complete = $3
		WHERE id = $1 AND result_removed_at IS NULL`, run, doc, res.End != nil && res.End.Complete); err != nil {
		return true, err
	}
	return true, s.recordEventlogManaged(ctx, tx, run, inp, res)
}

// recordEventlogManaged writes eventlog.configure_result or
// eventlog.clear_result for a run that reported, with the system as the actor
// and the person who asked in the details. No event is in it.
func (s *Service) recordEventlogManaged(ctx context.Context, tx pgx.Tx, run uuid.UUID, in eventrules.Input, res *eventrules.Result) error {
	var org, site, device uuid.UUID
	var name, asker string
	if err := tx.QueryRow(ctx, `SELECT r.organization_id, r.site_id, r.device_id, d.name, j.created_by_label
		FROM job_runs r JOIN jobs j ON j.id = r.job_id JOIN devices d ON d.id = r.device_id WHERE r.id = $1`, run).
		Scan(&org, &site, &device, &name, &asker); err != nil {
		return err
	}
	d := map[string]any{"device": name, "askedBy": asker, "operation": in.Op, "channel": in.Channels[0]}
	action, outcome := "eventlog.configure_result", audit.Success
	switch {
	case res.Change != nil:
		d["before"], d["after"], d["applied"] = res.Change.Before, res.Change.After, res.Change.Applied
		if res.Change.Crash != nil {
			d["crashOnAuditFail"] = res.Change.Crash
		}
		if res.Change.Note != "" {
			d["note"] = res.Change.Note
		}
		if !res.Change.Applied {
			outcome = audit.Denied
		}
	case res.Cleared != nil:
		cl := res.Cleared
		action = "eventlog.clear_result"
		d["countBefore"], d["sizeBefore"], d["countAfter"], d["cleared"] = cl.CountBefore, cl.SizeBefore, cl.CountAfter, cl.Cleared
		d["backup"], d["backupSize"], d["backupSha256"] = cl.Backup, cl.BackupSize, cl.BackupSHA256
		if cl.Note != "" {
			d["note"] = cl.Note
		}
		if !cl.Cleared {
			outcome = audit.Denied
		}
	default:
		return nil // an error line: the run's own status says it
	}
	if err := s.audit.Write(ctx, tx, audit.Event{
		Actor: audit.SystemActor("eventlog"), Action: action, Outcome: outcome,
		OrganizationID: org, SiteID: site, DeviceID: device, TargetType: "job_run", TargetID: run.String(), Details: d,
	}); err != nil {
		return err
	}
	if res.Cleared != nil && res.Cleared.Cleared {
		return s.raiseLogCleared(ctx, tx, run, device, name, asker, res.Cleared)
	}
	return nil
}

// raiseLogCleared opens the Log cleared alert for a clear made through
// EasyRMM (ADR-0068, Clearing a log; ADR-0060, Detections). Windows records a
// clear (1102 in the Security log, 104 in the System log), and a stolen
// administrator account clearing logs through the console is what the alert
// is for, so a clear made here is not left out as one of EasyRMM's own
// changes: the alert names the eventlog.clear record and the person who made
// it, and never an event. It is critical and stays open until someone
// resolves it.
func (s *Service) raiseLogCleared(ctx context.Context, tx pgx.Tx, run, device uuid.UUID, deviceName, asker string, cl *eventrules.Cleared) error {
	var rec int64
	err := tx.QueryRow(ctx, `SELECT id FROM audit_log WHERE action = 'eventlog.clear' AND target_type = 'job_run' AND target_id = $1 ORDER BY id LIMIT 1`, run.String()).Scan(&rec)
	if errors.Is(err, pgx.ErrNoRows) {
		rec = 0
	} else if err != nil {
		return err
	}
	detail := fmt.Sprintf("The %s log on %s was cleared through EasyRMM by %s", cl.Channel, deviceName, asker)
	if rec > 0 {
		detail += fmt.Sprintf(" (audit record %d, eventlog.clear)", rec)
	}
	detail += ". "
	if cl.Backup != "" {
		detail += "A backup is on the computer: " + cl.Backup + "."
	} else {
		detail += "No backup was kept."
	}
	_, err = tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
		VALUES (NULL, $1, 'Log cleared', 'log_cleared', NULL, 0, 'critical', $2, $3, left($4, 500), 0, 0, $5)`,
		device, "clear:"+run.String(), cl.Channel, detail, s.now().UTC())
	return err
}
