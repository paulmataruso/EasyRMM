package schedule

// Feature 11, slices 4 and 5: what a run came to (the execution report), the notices a failure raises, retrying only the
// devices that failed, a second person's approval of a sensitive task, a dry run, and the calendar.

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"slices"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/notify"
)

// legacyApproval marks a sensitive task that existed before approvals: it keeps running until what it does changes.
const legacyApproval = "legacy"

// The kinds of notice and alert a task raises.
const (
	NoticeTaskFailed   = "scheduled_task_failed"
	NoticeNeedsApprove = "scheduled_task_approval"
	AlertTaskFailed    = "task_failed"
)

// Run outcomes: what a run's jobs came to once every one had ended.
const (
	OutcomeSucceeded = "succeeded"
	OutcomePartial   = "partial"
	OutcomeFailed    = "failed"
)

// MaxReportDevices bounds the devices an execution report lists one by one; the counts and the retry cover all.
const MaxReportDevices = 500

// notApproved is why a sensitive task that nobody has approved does not start.
const notApproved = " Not started: this task is waiting for a second person to approve it."

// Notices raises and resolves the console's notices (notify.Service).
type Notices interface {
	RaiseNotice(ctx context.Context, org *uuid.UUID, kind, subject, title, detail string) error
	ResolveNotice(ctx context.Context, org *uuid.UUID, kind, subject string) error
}

// SetNotices gives the Service the notices a failed run and a task waiting for approval raise; without them it raises none.
func (s *Service) SetNotices(n Notices) { s.notices = n }

// Report is the execution report of a run: what each job came to on each device.
type Report struct {
	Total     int            `json:"total"`
	Succeeded int            `json:"succeeded"`
	Failed    int            `json:"failed"`
	Canceled  int            `json:"canceled"`
	Statuses  map[string]int `json:"statuses"`
	// Devices lists up to MaxReportDevices results, failures first.
	Devices   []ReportDevice `json:"devices"`
	Truncated bool           `json:"truncated"`
}

// ReportDevice is one device's result in a run.
type ReportDevice struct {
	DeviceID uuid.UUID `json:"deviceId"`
	Name     string    `json:"name"`
	Status   string    `json:"status"`
	ExitCode *int      `json:"exitCode,omitempty"`
	Error    string    `json:"error,omitempty"`
	JobID    uuid.UUID `json:"jobId"`
}

// failedStatus says a job's end counts as a failure a retry may try again: a canceled job is someone's decision.
func failedStatus(s string) bool {
	return s == "failed" || s == "timed_out" || s == "lost" || s == "expired"
}

const runColumns = `r.id, r.automation_id, r.occurrence_key, r.scheduled_for, r.state, r.detail, r.started_at, r.completed_at, r.job_ids,
	r.outcome, r.assessed_at, r.retry_of, cardinality(r.failed_devices), EXISTS (SELECT 1 FROM automation_runs x WHERE x.retry_of = r.id)`

func scanRun(row pgx.Row, report ...**Report) (*Run, error) {
	var r Run
	dest := []any{&r.ID, &r.TaskID, &r.OccurrenceKey, &r.ScheduledFor, &r.State, &r.Detail, &r.StartedAt, &r.CompletedAt, &r.JobIDs,
		&r.Outcome, &r.AssessedAt, &r.RetryOf, &r.Failed, &r.Retried}
	for _, p := range report {
		dest = append(dest, p)
	}
	if err := row.Scan(dest...); err != nil {
		return nil, err
	}
	if r.JobIDs == nil {
		r.JobIDs = []uuid.UUID{}
	}
	return &r, nil
}

// GetRun returns one run of a task with its execution report.
func (s *Service) GetRun(ctx context.Context, c access.Caller, taskID, runID uuid.UUID) (*Run, error) {
	if _, err := s.Get(ctx, c, taskID); err != nil {
		return nil, err
	}
	var r *Run
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var rep *Report
		var err error
		r, err = scanRun(tx.QueryRow(ctx, `SELECT `+runColumns+`, r.report FROM automation_runs r WHERE r.id = $1 AND r.automation_id = $2`, runID, taskID), &rep)
		if r != nil {
			r.Report = rep
		}
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return r, err
}

// ---- what a sensitive task needs ----

// Sensitive says the task does what a second person should approve: it restarts or shuts devices down, stops or restarts
// a service, or uninstalls software.
func (t *Task) Sensitive() bool {
	switch t.StepKind {
	case StepRestart, StepShutdown:
		return true
	case StepService:
		return t.Step.Action != jobs.MaintServiceStart
	case StepSoftware:
		return t.Step.Software != nil && t.Step.Software.Action == "uninstall"
	}
	return false
}

// fingerprint is what an approval is bound to: what the task does and whom it reaches. The name, the time and the
// window are the owner's to change.
func (t *Task) fingerprint() string {
	ids := slices.Clone(t.Targets.DeviceIDs)
	slices.SortFunc(ids, func(a, b uuid.UUID) int { return strings.Compare(a.String(), b.String()) })
	b, _ := json.Marshal(struct {
		Org  uuid.UUID
		Site *uuid.UUID
		Kind string
		Step Step
		IDs  []uuid.UUID
		Sel  *jobs.Selection
	}{t.OrganizationID, t.SiteID, t.StepKind, t.Step, ids, t.Targets.Selection})
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}

// noticeApproval opens, or resolves, the notice that a task is waiting for a second person.
func (s *Service) noticeApproval(ctx context.Context, t *Task) {
	if s.notices == nil || t == nil {
		return
	}
	var err error
	if t.NeedsApproval && !t.Approved && t.State != StateCanceled && t.State != StateCompleted {
		err = s.notices.RaiseNotice(ctx, &t.OrganizationID, NoticeNeedsApprove, t.ID.String(), fmt.Sprintf("Scheduled task %q is waiting for approval", t.Name),
			"It "+strings.ToLower(describeSensitive(t))+". It will not run until a second person approves it on the Scheduled tasks page.")
	} else {
		err = s.notices.ResolveNotice(ctx, &t.OrganizationID, NoticeNeedsApprove, t.ID.String())
	}
	if err != nil && ctx.Err() == nil {
		s.log.Warn("schedule: the approval notice could not be updated", "task", t.ID, "error", err)
	}
}

func describeSensitive(t *Task) string {
	switch t.StepKind {
	case StepRestart:
		return "Restarts computers"
	case StepShutdown:
		return "Shuts computers down"
	case StepService:
		return "Stops or restarts a service"
	}
	return "Uninstalls software"
}

// Approve records a second person's approval of a sensitive task as it is now. The person who last saved the task is its
// owner and cannot approve it, except a super administrator, who may as a last resort; the audit trail says so. Any change
// to what the task does or whom it reaches takes the approval away.
func (s *Service) Approve(ctx context.Context, c access.Caller, id uuid.UUID) (*Task, error) {
	if c.Principal == nil {
		return nil, apperr.Forbidden()
	}
	var out *Task
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		t, err := s.lock(ctx, tx, c, id)
		if err != nil {
			return err
		}
		switch {
		case t.State == StateCanceled || t.State == StateCompleted:
			return errFinished
		case !t.NeedsApproval:
			return apperr.Conflict("no_approval_needed", "That task does not need approval.")
		case t.Approved && t.approvedFP != legacyApproval:
			return apperr.Conflict("already_approved", "That task is already approved.")
		}
		self := t.OwnerID == c.Actor.ID
		if self && !c.Principal.IsSuperAdmin() {
			return apperr.Conflict("same_person", "A second person must approve this task: you saved it last.")
		}
		if _, err := tx.Exec(ctx, `UPDATE automations SET approved_by = $2, approved_at = $3, approved_fingerprint = $4 WHERE id = $1`,
			id, c.Actor.ID, s.now(), t.fingerprint()); err != nil {
			return err
		}
		if out, err = s.reload(ctx, tx, c, id); err != nil {
			return err
		}
		d := details(out)
		d["selfApproved"] = self
		return s.auditTx(ctx, tx, c.Actor, "automation.approve", out, audit.Success, d)
	})
	if err == nil {
		s.noticeApproval(ctx, out)
	}
	return out, err
}

// ---- the execution report and the failure notices ----

// assess writes the execution report of every finished run whose jobs have all ended, opens the alerts and the notice a
// failure raises (and closes those a clean run clears).
func (s *Service) assess(ctx context.Context) error {
	var ids []uuid.UUID
	if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT r.id FROM automation_runs r WHERE r.assessed_at IS NULL AND r.completed_at IS NOT NULL
			AND NOT EXISTS (SELECT 1 FROM job_runs jr WHERE jr.job_id = ANY (r.job_ids) AND jr.status IN ('queued', 'sent', 'running'))
			ORDER BY r.completed_at LIMIT 100`)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id uuid.UUID
			if err := rows.Scan(&id); err != nil {
				return err
			}
			ids = append(ids, id)
		}
		return rows.Err()
	}); err != nil {
		return err
	}
	for _, id := range ids {
		if err := s.assessRun(ctx, id); err != nil && ctx.Err() == nil {
			s.log.Error("schedule: writing a run's report failed", "run", id, "error", err)
		}
	}
	return nil
}

func (s *Service) assessRun(ctx context.Context, runID uuid.UUID) error {
	var t *Task
	var outcome string
	var rep Report
	err := s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var taskID uuid.UUID
		var key, state string
		var jobIDs []uuid.UUID
		var done *time.Time
		if err := tx.QueryRow(ctx, `SELECT automation_id, occurrence_key, state, job_ids, assessed_at FROM automation_runs WHERE id = $1 FOR UPDATE`, runID).
			Scan(&taskID, &key, &state, &jobIDs, &done); err != nil {
			return err
		}
		if done != nil {
			return nil
		}
		var err error
		if t, err = scanTask(tx.QueryRow(ctx, taskSelect+` WHERE a.id = $1`, taskID)); err != nil {
			return err
		}
		rows, err := tx.Query(ctx, `SELECT jr.device_id, d.name, jr.status, jr.exit_code, left(jr.error, 300), jr.job_id
			FROM job_runs jr JOIN devices d ON d.id = jr.device_id WHERE jr.job_id = ANY ($1) ORDER BY lower(d.name), d.id`, jobIDs)
		if err != nil {
			return err
		}
		var all []ReportDevice
		for rows.Next() {
			var d ReportDevice
			if err := rows.Scan(&d.DeviceID, &d.Name, &d.Status, &d.ExitCode, &d.Error, &d.JobID); err != nil {
				rows.Close()
				return err
			}
			all = append(all, d)
		}
		rows.Close()
		if err := rows.Err(); err != nil {
			return err
		}
		if slices.ContainsFunc(all, func(d ReportDevice) bool { return d.Status == "queued" || d.Status == "sent" || d.Status == "running" }) {
			return nil // a job began again since the list was read
		}
		rep = Report{Statuses: map[string]int{}, Devices: []ReportDevice{}}
		var failed, ok []uuid.UUID
		var failures []ReportDevice
		for _, d := range all {
			rep.Total++
			rep.Statuses[d.Status]++
			switch {
			case d.Status == "succeeded":
				rep.Succeeded++
				ok = append(ok, d.DeviceID)
			case d.Status == "canceled":
				rep.Canceled++
			case failedStatus(d.Status):
				rep.Failed++
				failed = append(failed, d.DeviceID)
				failures = append(failures, d)
			}
		}
		// Failures first, so a long list is cut where it matters least.
		listed := append(failures, slices.DeleteFunc(slices.Clone(all), func(d ReportDevice) bool { return failedStatus(d.Status) })...)
		if len(listed) > MaxReportDevices {
			listed, rep.Truncated = listed[:MaxReportDevices], true
		}
		rep.Devices = listed
		switch {
		case state == RunSkipped:
		case rep.Total == 0 && state == RunFailed:
			outcome = OutcomeFailed
		case rep.Total == 0:
		case rep.Failed == 0 && state == RunFailed:
			outcome = OutcomePartial
		case rep.Failed == 0:
			outcome = OutcomeSucceeded
		case rep.Failed == rep.Total:
			outcome = OutcomeFailed
		default:
			outcome = OutcomePartial
		}
		if failed == nil {
			failed = []uuid.UUID{}
		}
		if _, err := tx.Exec(ctx, `UPDATE automation_runs SET outcome = $2, report = $3, failed_devices = $4, assessed_at = $5 WHERE id = $1`,
			runID, outcome, rep, failed, s.now()); err != nil {
			return err
		}
		if len(failures) > 0 {
			subjects, texts := make([]uuid.UUID, 0, len(failures)), make([]string, 0, len(failures))
			for _, d := range failures {
				subjects = append(subjects, d.DeviceID)
				text := fmt.Sprintf("Scheduled task %q did not finish on this computer (%s).", t.Name, strings.ReplaceAll(d.Status, "_", " "))
				if d.Error != "" {
					text += " " + d.Error
				}
				texts = append(texts, text)
			}
			if _, err := tx.Exec(ctx, `INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, subject, subject_label, detail, value, last_value, opened_at)
				SELECT NULL, x.d, 'A scheduled task failed', $1, NULL, 0, 'warning', $2, left($3, 200), left(x.t, 500), 0, 0, now()
				FROM unnest($4::uuid[], $5::text[]) AS x (d, t)
				ON CONFLICT (device_id, kind, subject) WHERE kind = 'task_failed' AND status <> 'resolved' DO UPDATE SET detail = excluded.detail`,
				AlertTaskFailed, t.ID.String(), t.Name, subjects, texts); err != nil {
				return err
			}
		}
		if len(ok) > 0 {
			if _, err := tx.Exec(ctx, `UPDATE alerts SET status = 'resolved', resolved_at = now(), resolution = 'cleared'
				WHERE kind = $1 AND subject = $2 AND device_id = ANY ($3) AND status <> 'resolved'`, AlertTaskFailed, t.ID.String(), ok); err != nil {
				return err
			}
		}
		act, res := "automation.run_assessed", audit.Success
		if outcome == OutcomeFailed || outcome == OutcomePartial {
			res = audit.Failure
		}
		d := details(t)
		d["occurrence"], d["outcome"], d["total"], d["succeeded"], d["failed"] = key, outcome, rep.Total, rep.Succeeded, rep.Failed
		return s.auditTx(ctx, tx, audit.SystemActor("scheduler"), act, t, res, d)
	})
	if errors.Is(err, pgx.ErrNoRows) || err != nil || t == nil {
		return err
	}
	s.noticeRun(ctx, t, outcome, &rep)
	return nil
}

// noticeRun opens the task's notice when a run failed, in whole or in part, and closes it when a run came out clean.
func (s *Service) noticeRun(ctx context.Context, t *Task, outcome string, rep *Report) {
	if s.notices == nil {
		return
	}
	var err error
	switch outcome {
	case OutcomeFailed, OutcomePartial:
		title := fmt.Sprintf("Scheduled task %q failed", t.Name)
		detail := "The run's report says which computers it failed on; the Scheduled tasks page can retry only those."
		if rep.Total > 0 {
			title = fmt.Sprintf("Scheduled task %q failed on %d of %d computers", t.Name, rep.Failed, rep.Total)
		} else {
			detail = "The run did not start. Its history says why."
		}
		err = s.notices.RaiseNotice(ctx, &t.OrganizationID, NoticeTaskFailed, t.ID.String(), title, detail)
	case OutcomeSucceeded:
		err = s.notices.ResolveNotice(ctx, &t.OrganizationID, NoticeTaskFailed, t.ID.String())
	}
	if err != nil && ctx.Err() == nil {
		s.log.Warn("schedule: the failure notice could not be updated", "task", t.ID, "error", err)
	}
}

// ---- retrying only what failed ----

// Retry makes a new run of a finished run's failed devices and no others: the same step, the owner's permissions and
// the script's hash checked again, and the window and approval held to as for any run. A run is retried once; the retry
// can itself be retried.
//
// When the library's script is no longer the one the task pinned, the retry is refused (script_changed) unless
// acknowledgeScript names the script's current hash: the retry then runs that version and pins the task to it, as saving
// the task again would, and the audit record names both hashes. A finished one-off task cannot be saved again, so this is
// how its failed computers get the fixed script.
func (s *Service) Retry(ctx context.Context, c access.Caller, taskID, runID uuid.UUID, acknowledgeScript string) (*Run, error) {
	var created uuid.UUID
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		t, err := s.lock(ctx, tx, c, taskID)
		if err != nil {
			return err
		}
		if t.State == StateCanceled {
			return errFinished
		}
		repinned, err := s.acknowledge(ctx, tx, c, t, acknowledgeScript)
		if err != nil {
			return err
		}
		var assessed *time.Time
		var failed []uuid.UUID
		var at time.Time
		if err := tx.QueryRow(ctx, `SELECT assessed_at, failed_devices, scheduled_for FROM automation_runs WHERE id = $1 AND automation_id = $2`, runID, taskID).
			Scan(&assessed, &failed, &at); errors.Is(err, pgx.ErrNoRows) {
			return apperr.NotFound()
		} else if err != nil {
			return err
		}
		switch {
		case assessed == nil:
			return apperr.Conflict("run_open", "That run's jobs have not all ended yet.")
		case len(failed) == 0:
			return apperr.Conflict("nothing_failed", "No computer failed in that run.")
		}
		err = tx.QueryRow(ctx, `INSERT INTO automation_runs (automation_id, organization_id, site_id, occurrence_key, scheduled_for, state, detail, only_devices, retry_of)
			VALUES ($1, $2, $3, $4, $5, 'pending', $6, $7, $8) ON CONFLICT DO NOTHING RETURNING id`,
			taskID, t.OrganizationID, t.SiteID, "retry-"+strings.ReplaceAll(runID.String(), "-", ""), s.now(),
			fmt.Sprintf(" Retry of the %d computer(s) that failed in the run of %s.", len(failed), at.UTC().Format("2006-01-02 15:04 UTC")), failed, runID).Scan(&created)
		if errors.Is(err, pgx.ErrNoRows) {
			return apperr.Conflict("already_retried", "The computers that failed in that run were already retried.")
		}
		if err != nil {
			return err
		}
		d := details(t)
		d["run"], d["retry"], d["devices"] = runID.String(), created.String(), len(failed)
		if repinned != "" {
			d["scriptPinnedBefore"], d["scriptPinnedNow"] = t.ScriptSHA256, repinned
		}
		return s.auditTx(ctx, tx, c.Actor, "automation.retry", t, audit.Success, d)
	})
	if err != nil {
		return nil, err
	}
	// Made now, not at the next tick; if this stops here the pending run is picked up again within minutes.
	if err := s.execute(context.WithoutCancel(ctx), created); err != nil {
		s.log.Error("schedule: running a retry failed", "run", created, "error", err)
	}
	return s.GetRun(ctx, c, taskID, created)
}

// acknowledge handles the script pin of a retry: "" when the pin stands, else the hash the task is now pinned to. The
// task's row is moved to it, and its owner becomes the caller, as when a task is saved again.
func (s *Service) acknowledge(ctx context.Context, tx pgx.Tx, c access.Caller, t *Task, ack string) (string, error) {
	if t.StepKind != StepScript || t.ScriptMissing || (!t.ScriptChanged && ack == "") {
		return "", nil
	}
	sc, err := s.pin(ctx, c, *t.ScriptID, t.OrganizationID, t.SiteID)
	if err != nil {
		return "", err
	}
	if sc.SHA256 == t.ScriptSHA256 {
		return "", nil
	}
	switch {
	case ack == "":
		return "", apperr.Conflict("script_changed", fmt.Sprintf("The script has changed since the task was saved (pinned %.12s, now %.12s). Review it, then retry with the current script.", t.ScriptSHA256, sc.SHA256))
	case ack != sc.SHA256:
		return "", apperr.Conflict("script_changed_again", fmt.Sprintf("The script is now %.12s, not the version you reviewed. Review it again.", sc.SHA256))
	}
	if _, err := tx.Exec(ctx, `UPDATE automations SET script_sha256 = $2, owner_id = $3 WHERE id = $1`, t.ID, sc.SHA256, c.Actor.ID); err != nil {
		return "", err
	}
	return sc.SHA256, nil
}

// ---- the dry run ----

// PreviewDevice is a computer a task would reach now.
type PreviewDevice struct {
	ID       uuid.UUID `json:"id"`
	Name     string    `json:"name"`
	Platform string    `json:"platform"`
	Online   bool      `json:"online"`
}

// Preview says what a task would do if it fired now, without doing it: the computers by name, and why it would not start.
type Preview struct {
	Devices []PreviewDevice `json:"devices"`
	// Count is every device reached; Devices lists at most 500.
	Count   int `json:"count"`
	Offline int `json:"offline"`
	// Held says why it would not start now (empty when it would): the window is not open, or approval is missing.
	Held string `json:"held"`
}

// DryRun lists the computers a task would reach now, as the caller can see them.
func (s *Service) DryRun(ctx context.Context, c access.Caller, id uuid.UUID) (*Preview, error) {
	t, err := s.Get(ctx, c, id)
	if err != nil {
		return nil, err
	}
	out := &Preview{Devices: []PreviewDevice{}}
	reason, w, err := s.gate(ctx, t)
	if err != nil {
		return nil, err
	}
	out.Held = strings.TrimSpace(strings.TrimPrefix(reason, " Not started:"))
	if t.NeedsApproval && !t.Approved && out.Held == "" {
		out.Held = strings.TrimSpace(strings.TrimPrefix(notApproved, " Not started:"))
	}
	var sc *jobs.Script
	if t.StepKind == StepScript && t.ScriptID != nil && !t.ScriptMissing {
		if sc, err = s.scripts.GetScript(ctx, c, *t.ScriptID); err != nil {
			return nil, err
		}
	}
	rt := t
	if sel := t.Targets.Selection; sel != nil && t.ScriptID != nil {
		ids, _, err := s.scripts.ResolveScriptSelection(ctx, c, *t.ScriptID, *sel)
		if err != nil {
			return nil, err
		}
		cp := *t
		cp.Targets.DeviceIDs = ids
		rt = &cp
		if len(ids) == 0 {
			return out, nil
		}
	}
	devs, offline, err := s.resolve(ctx, c, rt, sc, w, nil)
	if err != nil {
		return nil, err
	}
	slices.SortFunc(devs, func(a, b device) int { return strings.Compare(strings.ToLower(a.name), strings.ToLower(b.name)) })
	out.Count, out.Offline = len(devs), offline
	for _, d := range devs[:min(len(devs), MaxReportDevices)] {
		out.Devices = append(out.Devices, PreviewDevice{ID: d.id, Name: d.name, Platform: d.platform, Online: d.online})
	}
	return out, nil
}

// ---- the calendar ----

// MaxCalendarDays bounds the range of a calendar.
const MaxCalendarDays = 62

// CalendarEntry is one run, or one coming run, of a task.
type CalendarEntry struct {
	// Kind is "run" for one that was made, "upcoming" for one still to come.
	Kind             string     `json:"kind"`
	TaskID           uuid.UUID  `json:"taskId"`
	TaskName         string     `json:"taskName"`
	StepKind         string     `json:"stepKind"`
	OrganizationID   uuid.UUID  `json:"organizationId"`
	OrganizationName string     `json:"organizationName"`
	SiteID           *uuid.UUID `json:"siteId"`
	SiteName         string     `json:"siteName"`
	At               time.Time  `json:"at"`
	// State is a run's state, or the task's for an upcoming one; Outcome a run's, once known.
	State   string     `json:"state"`
	Outcome string     `json:"outcome"`
	RunID   *uuid.UUID `json:"runId"`
	// WindowName is the maintenance window the task is held to. OutsideWindow says this coming run falls outside it, so
	// it would be skipped. Waiting says the task needs an approval it does not have.
	WindowName    string `json:"windowName"`
	OutsideWindow bool   `json:"outsideWindow"`
	Waiting       bool   `json:"waiting"`
}

// CalendarQuery asks for the runs between two instants, for one organization or site or for all the caller sees.
type CalendarQuery struct {
	OrganizationID uuid.UUID
	SiteID         uuid.UUID
	From, To       time.Time
}

const maxCalendarPerTask, maxCalendarEntries = 200, 3000

// Calendar lists the runs of the tasks the caller can see between two instants: those that were made, and those still to come,
// each marked when it would fall outside the maintenance window its task is held to.
func (s *Service) Calendar(ctx context.Context, c access.Caller, q CalendarQuery) ([]CalendarEntry, error) {
	f := apperr.Fields{}
	f.Check(!q.From.IsZero() && q.To.After(q.From), "to", "Choose a range that ends after it starts.")
	f.Check(q.To.Sub(q.From) <= MaxCalendarDays*24*time.Hour, "to", fmt.Sprintf("Choose at most %d days.", MaxCalendarDays))
	if err := f.Err(); err != nil {
		return nil, err
	}
	tasks, err := s.list(ctx, c, Query{OrganizationID: q.OrganizationID, SiteID: q.SiteID}, `ORDER BY lower(a.name), a.id`, MaxTasks)
	if err != nil {
		return nil, err
	}
	out := []CalendarEntry{}
	byID := make(map[uuid.UUID]*Task, len(tasks))
	ids := make([]uuid.UUID, 0, len(tasks))
	for _, t := range tasks {
		byID[t.ID] = t
		ids = append(ids, t.ID)
	}
	entry := func(kind string, t *Task, at time.Time, state string) CalendarEntry {
		return CalendarEntry{Kind: kind, TaskID: t.ID, TaskName: t.Name, StepKind: t.StepKind, OrganizationID: t.OrganizationID,
			OrganizationName: t.OrganizationName, SiteID: t.SiteID, SiteName: t.SiteName, At: at, State: state, WindowName: t.WindowName,
			Waiting: t.NeedsApproval && !t.Approved}
	}
	now := s.now()
	for _, t := range tasks {
		if t.State != StateActive {
			continue
		}
		var win *notify.Window
		var loc *time.Location
		if t.WindowID != nil {
			if err := s.db.ReadTx(ctx, database.System, func(tx pgx.Tx) error {
				w, l, err := notify.LoadWindow(ctx, tx, *t.WindowID)
				if err == nil {
					win, loc = &w, l
				}
				if errors.Is(err, pgx.ErrNoRows) {
					return nil
				}
				return err
			}); err != nil {
				return nil, err
			}
		}
		after := q.From.Add(-time.Nanosecond)
		if now.After(after) {
			after = now
		}
		for n := 0; n < maxCalendarPerTask; n++ {
			at, ok := t.Schedule.Next(t.loc(), after)
			if !ok || !at.Before(q.To) {
				break
			}
			e := entry("upcoming", t, at, t.State)
			if t.WindowID != nil {
				e.OutsideWindow = win == nil || !win.Enabled || !notify.AllowsTasks(win.Purpose) || !win.ActiveAt(loc, at)
			}
			out = append(out, e)
			after = at
		}
	}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT r.id, r.automation_id, r.scheduled_for, r.state, r.outcome FROM automation_runs r
			WHERE r.automation_id = ANY ($1) AND r.scheduled_for >= $2 AND r.scheduled_for < $3 ORDER BY r.scheduled_for LIMIT $4`,
			ids, q.From, q.To, maxCalendarEntries)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var id, task uuid.UUID
			var at time.Time
			var state, outcome string
			if err := rows.Scan(&id, &task, &at, &state, &outcome); err != nil {
				return err
			}
			e := entry("run", byID[task], at, state)
			e.Outcome, e.RunID = outcome, &id
			out = append(out, e)
		}
		return rows.Err()
	})
	if err != nil {
		return nil, err
	}
	slices.SortStableFunc(out, func(a, b CalendarEntry) int { return a.At.Compare(b.At) })
	if len(out) > maxCalendarEntries {
		out = out[:maxCalendarEntries]
	}
	return out, nil
}
