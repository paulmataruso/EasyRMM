//go:build integration

package schedule

import (
	"context"
	"errors"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// approve marks a task approved the way migration 00222 does for tasks that existed before approvals.
func (f *fixture) approve(ids ...uuid.UUID) {
	f.t.Helper()
	for _, id := range ids {
		f.exec(`UPDATE automations SET approved_fingerprint = 'legacy', approved_by = owner_id, approved_at = now() WHERE id = $1`, id)
	}
}

// ended sets how a device's job ended.
func (f *fixture) ended(job, device uuid.UUID, status string) {
	f.t.Helper()
	f.exec(`UPDATE job_runs SET status = $3, finished_at = now(), exit_code = CASE WHEN $3 = 'succeeded' THEN 0 ELSE 1 END,
		error = CASE WHEN $3 = 'succeeded' THEN '' ELSE 'it broke' END WHERE job_id = $1 AND device_id = $2`, job, device, status)
}

type recorder struct {
	mu       sync.Mutex
	open     map[string]string
	resolved []string
}

func (r *recorder) RaiseNotice(_ context.Context, _ *uuid.UUID, kind, subject, title, _ string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.open == nil {
		r.open = map[string]string{}
	}
	r.open[kind+"/"+subject] = title
	return nil
}

func (r *recorder) ResolveNotice(_ context.Context, _ *uuid.UUID, kind, subject string) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	delete(r.open, kind+"/"+subject)
	r.resolved = append(r.resolved, kind+"/"+subject)
	return nil
}

func TestSensitiveTaskWaitsForASecondPerson(t *testing.T) {
	f := newFixture(t)
	rec := &recorder{}
	f.svc.SetNotices(rec)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	other := f.user("other@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	super := f.user("root@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	f.device("lin-a")

	task, err := f.svc.Create(f.ctx, tech, f.action(StepRestart, Step{}))
	if err != nil {
		t.Fatal(err)
	}
	if !task.NeedsApproval || task.Approved {
		t.Fatalf("a new restart task: needs %v approved %v", task.NeedsApproval, task.Approved)
	}
	if _, ok := rec.open[NoticeNeedsApprove+"/"+task.ID.String()]; !ok {
		t.Fatal("no notice says the task is waiting")
	}
	// Not approved: it fires, and is skipped with the reason.
	f.fireAt(due)
	r := f.runs(task.ID)
	if len(r) != 1 || r[0].State != RunSkipped || !strings.Contains(r[0].Detail, "approve") || len(r[0].JobIDs) != 0 {
		t.Fatalf("runs: %+v", r)
	}
	// The person who saved it cannot approve it; a person who cannot manage it here cannot either.
	var ce *apperr.Error
	if _, err := f.svc.Approve(f.ctx, tech, task.ID); !errors.As(err, &ce) || ce.Code != "same_person" {
		t.Fatalf("self approval: %v", err)
	}
	ro := f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	if _, err := f.svc.Approve(f.ctx, ro, task.ID); err == nil {
		t.Fatal("a viewer approved")
	}
	got, err := f.svc.Approve(f.ctx, other, task.ID)
	if err != nil || !got.Approved || got.ApprovedByEmail != "other@example.com" {
		t.Fatalf("approve: %+v %v", got, err)
	}
	if _, ok := rec.open[NoticeNeedsApprove+"/"+task.ID.String()]; ok {
		t.Fatal("the approval notice stayed open")
	}
	if _, err := f.svc.Approve(f.ctx, other, task.ID); !errors.As(err, &ce) || ce.Code != "already_approved" {
		t.Fatalf("approving twice: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.approve'`); n != 1 {
		t.Fatalf("%d approve records", n)
	}
	// Approved: the next occurrence runs.
	f.fireAt(due.Add(24 * time.Hour))
	if r := f.runs(task.ID); len(r) != 2 || r[0].State != RunSucceeded || len(r[0].JobIDs) == 0 {
		t.Fatalf("runs after approval: %+v", r)
	}
	// Changing what it does takes the approval away; renaming does not.
	name := "Renamed"
	if got, err = f.svc.Update(f.ctx, tech, task.ID, Patch{Name: &name}); err != nil || !got.Approved {
		t.Fatalf("rename: %+v %v", got, err)
	}
	if got, err = f.svc.Update(f.ctx, tech, task.ID, Patch{Step: &Step{Platform: "linux"}}); err != nil || got.Approved {
		t.Fatalf("a changed step stayed approved: %+v %v", got, err)
	}
	// A super administrator may approve their own task, and the record says so.
	mine, err := f.svc.Create(f.ctx, super, f.action(StepShutdown, Step{}))
	if err != nil {
		t.Fatal(err)
	}
	if got, err = f.svc.Approve(f.ctx, super, mine.ID); err != nil || !got.Approved {
		t.Fatalf("super admin: %+v %v", got, err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.approve' AND details->>'selfApproved' = 'true'`); n != 1 {
		t.Fatalf("%d self-approval records", n)
	}
	// A script task needs none.
	sc := f.script(tech, "echo hi\n")
	plain, _ := f.svc.Create(f.ctx, tech, f.input(sc, daily()))
	if plain.NeedsApproval || !plain.Approved {
		t.Fatalf("script task: %+v", plain)
	}
	if _, err := f.svc.Approve(f.ctx, other, plain.ID); !errors.As(err, &ce) || ce.Code != "no_approval_needed" {
		t.Fatalf("approving a script task: %v", err)
	}
}

func TestReportFailureNoticesAndRetry(t *testing.T) {
	f := newFixture(t)
	rec := &recorder{}
	f.svc.SetNotices(rec)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	a, b, c := f.device("a"), f.device("b"), f.device("c")
	sc := f.script(tech, "echo hi\n")
	task, err := f.svc.Create(f.ctx, tech, f.input(sc, daily()))
	if err != nil {
		t.Fatal(err)
	}
	f.fireAt(due)
	run := f.runs(task.ID)[0]
	if run.Outcome != "" || run.AssessedAt != nil {
		t.Fatalf("report before the jobs ended: %+v", run)
	}
	// One device is still working: no report yet.
	job := run.JobIDs[0]
	f.ended(job, a, "failed")
	f.ended(job, b, "succeeded")
	f.fireAt(due.Add(time.Minute))
	if got := f.runs(task.ID)[0]; got.AssessedAt != nil {
		t.Fatalf("assessed with a job open: %+v", got)
	}
	f.ended(job, c, "timed_out")
	f.fireAt(due.Add(2 * time.Minute))
	got, err := f.svc.GetRun(f.ctx, tech, task.ID, run.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.Outcome != OutcomePartial || got.Failed != 2 || got.Retried || got.Report == nil || got.Report.Total != 3 || got.Report.Succeeded != 1 ||
		got.Report.Failed != 2 || len(got.Report.Devices) != 3 || got.Report.Devices[0].Status == "succeeded" || got.Report.Statuses["timed_out"] != 1 {
		t.Fatalf("run: %+v report %+v", got, got.Report)
	}
	// Each failed computer has an alert of its own, and the task has one notice.
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'task_failed' AND subject = $1 AND status <> 'resolved' AND device_id IN ($2, $3)`, task.ID.String(), a, c); n != 2 {
		t.Fatalf("%d alerts", n)
	}
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'task_failed' AND device_id = $1`, b); n != 0 {
		t.Fatal("an alert for the computer that finished")
	}
	if title := rec.open[NoticeTaskFailed+"/"+task.ID.String()]; !strings.Contains(title, "2 of 3") {
		t.Fatalf("notice: %q", title)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.run_assessed' AND details->>'outcome' = 'partial'`); n != 1 {
		t.Fatalf("%d report records", n)
	}
	// The report is written once, however often the scheduler looks.
	f.fireAt(due.Add(3 * time.Minute))
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.run_assessed'`); n != 1 {
		t.Fatalf("%d report records after another tick", n)
	}

	// Retry reaches the two that failed, and no other.
	var ce *apperr.Error
	ro := f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	if _, err := f.svc.Retry(f.ctx, ro, task.ID, run.ID, ""); err == nil {
		t.Fatal("a viewer retried")
	}
	re, err := f.svc.Retry(f.ctx, tech, task.ID, run.ID, "")
	if err != nil {
		t.Fatal(err)
	}
	if re.State != RunSucceeded || re.RetryOf == nil || *re.RetryOf != run.ID || len(re.JobIDs) != 1 {
		t.Fatalf("retry: %+v", re)
	}
	if n := f.count(`SELECT count(*) FROM job_runs WHERE job_id = $1`, re.JobIDs[0]); n != 2 {
		t.Fatalf("the retry reached %d computers", n)
	}
	if n := f.count(`SELECT count(*) FROM job_runs WHERE job_id = $1 AND device_id = $2`, re.JobIDs[0], b); n != 0 {
		t.Fatal("the retry reached the computer that had finished")
	}
	if _, err := f.svc.Retry(f.ctx, tech, task.ID, run.ID, ""); !errors.As(err, &ce) || ce.Code != "already_retried" {
		t.Fatalf("second retry: %v", err)
	}
	if again, _ := f.svc.GetRun(f.ctx, tech, task.ID, run.ID); !again.Retried {
		t.Fatal("the run does not say it was retried")
	}
	// The retry's own jobs: a finishing clears the alert and the notice; the one that failed again keeps its alert.
	f.ended(re.JobIDs[0], a, "succeeded")
	f.ended(re.JobIDs[0], c, "succeeded")
	f.fireAt(due.Add(4 * time.Minute))
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'task_failed' AND subject = $1 AND status <> 'resolved'`, task.ID.String()); n != 0 {
		t.Fatalf("%d alerts stayed open", n)
	}
	if _, open := rec.open[NoticeTaskFailed+"/"+task.ID.String()]; open {
		t.Fatal("the failure notice stayed open after a clean retry")
	}
	if _, err := f.svc.Retry(f.ctx, tech, task.ID, re.ID, ""); !errors.As(err, &ce) || ce.Code != "nothing_failed" {
		t.Fatalf("retry of a clean run: %v", err)
	}
	// A run that failed to start is a failure too, with a notice and no report to retry.
	f.exec(`UPDATE users SET status = 'disabled' WHERE id = $1`, tech.Actor.ID)
	f.fireAt(due.Add(24 * time.Hour))
	last := f.runs(task.ID)[0]
	if last.State != RunFailed || last.Outcome != OutcomeFailed || last.Failed != 0 {
		t.Fatalf("a run that could not start: %+v", last)
	}
	if _, open := rec.open[NoticeTaskFailed+"/"+task.ID.String()]; !open {
		t.Fatal("no notice for a run that did not start")
	}
}

func TestDryRunAndCalendar(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.device("alpha")
	f.winDevice("bravo")
	w := f.window("tasks", "03:00", 120) // the site's zone is New York: 08:00 to 10:00 UTC

	in := f.action(StepRestart, Step{})
	in.WindowID = &w
	in.Name = "In window"
	inside, err := f.svc.Create(f.ctx, tech, in)
	if err != nil {
		t.Fatal(err)
	}
	// A task at another hour than its window's cannot be saved at all (slice 2), so the calendar's outside case is a
	// window that was moved afterwards.
	out := f.action(StepRestart, Step{})
	out.WindowID, out.Name = &w, "Moved"
	moved, err := f.svc.Create(f.ctx, tech, out)
	if err != nil {
		t.Fatal(err)
	}
	f.exec(`UPDATE site_maintenance_windows SET start_local = '22:00' WHERE id = $1`, w)

	pv, err := f.svc.DryRun(f.ctx, tech, inside.ID)
	if err != nil {
		t.Fatal(err)
	}
	if pv.Count != 2 || len(pv.Devices) != 2 || pv.Devices[0].Name != "alpha" || !strings.Contains(pv.Held, "approval") && !strings.Contains(pv.Held, "window") {
		t.Fatalf("preview: %+v", pv)
	}
	if _, err := f.svc.DryRun(f.ctx, f.user("none@example.com"), inside.ID); err == nil {
		t.Fatal("a stranger ran a dry run")
	}

	from := time.Date(2026, 1, 5, 0, 0, 0, 0, time.UTC)
	entries, err := f.svc.Calendar(f.ctx, tech, CalendarQuery{OrganizationID: f.acme, From: from, To: from.AddDate(0, 0, 3)})
	if err != nil {
		t.Fatal(err)
	}
	// Daily at 03:00 New York (08:00 UTC) on the 6th and 7th: two each, all waiting for approval.
	if len(entries) != 4 || entries[0].Kind != "upcoming" || !entries[0].Waiting {
		t.Fatalf("entries: %d %+v", len(entries), entries)
	}
	for _, e := range entries {
		if !e.OutsideWindow {
			t.Fatalf("%s should fall outside its moved window: %+v", e.TaskName, e)
		}
	}
	f.exec(`UPDATE site_maintenance_windows SET start_local = '03:00' WHERE id = $1`, w)
	// The window opens on Tuesdays, the 6th.
	entries, _ = f.svc.Calendar(f.ctx, tech, CalendarQuery{OrganizationID: f.acme, From: from.AddDate(0, 0, 1), To: from.AddDate(0, 0, 2)})
	if len(entries) != 2 {
		t.Fatalf("entries on the Tuesday: %+v", entries)
	}
	for _, e := range entries {
		if e.OutsideWindow || e.WindowName != "Night" {
			t.Fatalf("inside its window: %+v", e)
		}
	}
	// Runs that were made show up in the past, with their outcome.
	f.approve(inside.ID, moved.ID)
	f.fireAt(due)
	past, err := f.svc.Calendar(f.ctx, tech, CalendarQuery{OrganizationID: f.acme, From: from, To: from.AddDate(0, 0, 2)})
	if err != nil {
		t.Fatal(err)
	}
	made := 0
	for _, e := range past {
		if e.Kind == "run" && e.RunID != nil && e.State == RunSucceeded {
			made++
		}
	}
	if made != 2 {
		t.Fatalf("%d runs on the calendar: %+v", made, past)
	}
	// Another organization's tasks are not on it, and the range is bounded.
	if e, _ := f.svc.Calendar(f.ctx, f.user("other@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex}), CalendarQuery{From: from, To: from.AddDate(0, 0, 3)}); len(e) != 0 {
		t.Fatalf("another organization sees %d entries", len(e))
	}
	if _, err := f.svc.Calendar(f.ctx, tech, CalendarQuery{From: from, To: from.AddDate(0, 0, 90)}); err == nil {
		t.Fatal("a 90-day range was accepted")
	}
	if _, err := f.svc.Calendar(f.ctx, tech, CalendarQuery{From: from, To: from}); err == nil {
		t.Fatal("an empty range was accepted")
	}
}
