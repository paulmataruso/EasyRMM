//go:build integration

package schedule

import (
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// A one-off task cannot be saved again once it has run, so a retry of its failed computer, after the script was fixed,
// must be able to acknowledge the new script itself: it runs that version, pins the task to it, is audited, and the
// computer's alert closes when the retried run succeeds. A finished task can then be deleted, keeping its history.
func TestOneOffRetryAfterTheScriptChanged(t *testing.T) {
	f := newFixture(t)
	rec := &recorder{}
	f.svc.SetNotices(rec)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	a, b := f.device("a"), f.device("b")
	sc := f.script(tech, "exit 1\n")
	task, err := f.svc.Create(f.ctx, tech, f.input(sc, Schedule{Kind: KindOnce, Date: "2026-01-06", At: "03:00"}))
	if err != nil {
		t.Fatal(err)
	}
	f.fireAt(due)
	run := f.runs(task.ID)[0]
	f.ended(run.JobIDs[0], a, "failed")
	f.ended(run.JobIDs[0], b, "succeeded")
	f.fireAt(due.Add(time.Minute))
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'task_failed' AND subject = $1 AND device_id = $2 AND status <> 'resolved'`, task.ID.String(), a); n != 1 {
		t.Fatalf("%d alerts open", n)
	}
	if g, _ := f.svc.Get(f.ctx, tech, task.ID); g.State != StateCompleted {
		t.Fatalf("state %q", g.State)
	}

	// The operator fixes the script.
	fixed := "echo fixed\n"
	if _, err := f.jobs.UpdateScript(f.ctx, tech, sc.ID, jobs.ScriptPatch{Body: &fixed}); err != nil {
		t.Fatal(err)
	}
	g, _ := f.svc.Get(f.ctx, tech, task.ID)
	if !g.ScriptChanged || g.ScriptCurrentSHA256 == "" || g.ScriptCurrentSHA256 == g.ScriptSHA256 {
		t.Fatalf("task after the edit: %+v", g)
	}
	pinned, current := g.ScriptSHA256, g.ScriptCurrentSHA256

	// Without an acknowledgement the retry is refused and nothing is made; a stale one is refused too.
	var ce *apperr.Error
	if _, err := f.svc.Retry(f.ctx, tech, task.ID, run.ID, ""); !errors.As(err, &ce) || ce.Code != "script_changed" {
		t.Fatalf("retry without acknowledgement: %v", err)
	}
	if _, err := f.svc.Retry(f.ctx, tech, task.ID, run.ID, strings.Repeat("0", 64)); !errors.As(err, &ce) || ce.Code != "script_changed_again" {
		t.Fatalf("retry with a stale acknowledgement: %v", err)
	}
	if n := len(f.runs(task.ID)); n != 1 {
		t.Fatalf("%d runs after refused retries", n)
	}
	ro := f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	if _, err := f.svc.Retry(f.ctx, ro, task.ID, run.ID, current); err == nil {
		t.Fatal("a viewer acknowledged a script")
	}

	re, err := f.svc.Retry(f.ctx, tech, task.ID, run.ID, current)
	if err != nil {
		t.Fatal(err)
	}
	if re.State != RunSucceeded || len(re.JobIDs) != 1 {
		t.Fatalf("retry: %+v", re)
	}
	if n := f.count(`SELECT count(*) FROM job_runs WHERE job_id = $1`, re.JobIDs[0]); n != 1 {
		t.Fatalf("the retry reached %d computers", n)
	}
	g, _ = f.svc.Get(f.ctx, tech, task.ID)
	if g.ScriptChanged || g.ScriptSHA256 != current {
		t.Fatalf("task not re-pinned: %+v", g)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.retry' AND details->>'scriptPinnedBefore' = $1 AND details->>'scriptPinnedNow' = $2`, pinned, current); n != 1 {
		t.Fatalf("%d audit rows name both hashes", n)
	}

	// The retried run succeeds on that computer: its alert closes as cleared, and the notice with it.
	f.ended(re.JobIDs[0], a, "succeeded")
	f.fireAt(due.Add(2 * time.Minute))
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'task_failed' AND subject = $1 AND device_id = $2 AND status = 'resolved' AND resolution = 'cleared'`, task.ID.String(), a); n != 1 {
		t.Fatalf("%d alerts cleared", n)
	}
	if n := f.count(`SELECT count(*) FROM alerts WHERE kind = 'task_failed' AND subject = $1 AND status <> 'resolved'`, task.ID.String()); n != 0 {
		t.Fatalf("%d alerts stayed open", n)
	}
	if _, open := rec.open[NoticeTaskFailed+"/"+task.ID.String()]; open {
		t.Fatal("the failure notice stayed open")
	}

	// A finished task can be deleted; its runs and the audit trail stay.
	if err := f.svc.Delete(f.ctx, ro, task.ID); err == nil {
		t.Fatal("a viewer deleted a task")
	}
	if err := f.svc.Delete(f.ctx, tech, task.ID); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Get(f.ctx, tech, task.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("get after delete: %v", err)
	}
	if l, _ := f.svc.List(f.ctx, tech, Query{}); len(l) != 0 {
		t.Fatalf("%d tasks listed after delete", len(l))
	}
	if n := f.count(`SELECT count(*) FROM automation_runs WHERE automation_id = $1`, task.ID); n != 2 {
		t.Fatalf("%d runs kept", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.delete' AND target_id = $1`, task.ID.String()); n != 1 {
		t.Fatalf("%d delete audit rows", n)
	}
}

func TestDeleteNeedsAFinishedTask(t *testing.T) {
	f := newFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.device("a")
	task, err := f.svc.Create(f.ctx, tech, f.input(f.script(tech, "echo\n"), daily()))
	if err != nil {
		t.Fatal(err)
	}
	var ce *apperr.Error
	if err := f.svc.Delete(f.ctx, tech, task.ID); !errors.As(err, &ce) || ce.Code != "task_active" {
		t.Fatalf("delete of an active task: %v", err)
	}
	if _, err := f.svc.Cancel(f.ctx, tech, task.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.Delete(f.ctx, tech, task.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.Delete(f.ctx, tech, task.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("second delete: %v", err)
	}
}
