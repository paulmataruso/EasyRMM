//go:build integration

package schedule

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/scriptlib"
)

func builtinScript(key, name, body string) scriptlib.Script {
	return scriptlib.Script{
		Entry:       scriptlib.Entry{Key: key, Name: name, Category: "Disk and storage", Shell: "bash", TimeoutSeconds: 120},
		Platform:    scriptlib.Linux,
		Description: "What " + name + " does.",
		Body:        body,
	}
}

func (f *fixture) sync(lib []scriptlib.Script) jobs.BuiltinSync {
	f.t.Helper()
	got, err := f.jobs.SyncBuiltinScripts(f.ctx, lib)
	if err != nil {
		f.t.Fatal(err)
	}
	return got
}

func (f *fixture) text(sql string, args ...any) (s string) {
	f.t.Helper()
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

// An upgrade that changes a built-in script's text takes the scheduled tasks
// that were in step with it along, in the same step, so that they keep
// running; a task that was out of step already stays flagged; a task on a
// script of the installation's own is not touched; and a task whose built-in
// script the upgrade removes says so (ADR-0094).
func TestBuiltinScriptUpgradeAndScheduledTasks(t *testing.T) {
	f := newFixture(t)
	f.jobs.FollowBuiltinScripts(f.svc)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	device := f.device("a")
	f.sync([]scriptlib.Script{
		builtinScript("linux.disk.space-check", "Disk space check", "df -h\n"),
		builtinScript("linux.disk.old-check", "Old check", "true\n"),
	})
	check := f.id(`SELECT id FROM scripts WHERE builtin_key = 'linux.disk.space-check'`)
	old := f.id(`SELECT id FROM scripts WHERE builtin_key = 'linux.disk.old-check'`)
	own := f.script(admin, "echo own\n")

	task := func(name string, script uuid.UUID) *Task {
		t.Helper()
		got, err := f.svc.Create(f.ctx, admin, Input{Name: name, OrganizationID: f.acme, ScriptID: script, Schedule: daily()})
		if err != nil {
			t.Fatal(err)
		}
		return got
	}
	inStep := task("Disk check", check)
	paused := task("Paused disk check", check)
	if _, err := f.svc.Pause(f.ctx, admin, paused.ID); err != nil {
		t.Fatal(err)
	}
	canceled := task("Canceled disk check", check)
	if _, err := f.svc.Cancel(f.ctx, admin, canceled.ID); err != nil {
		t.Fatal(err)
	}
	// A task saved against a text the script no longer has: out of step
	// before the upgrade, through something other than it.
	stale := task("Stale disk check", check)
	f.exec(`UPDATE automations SET script_sha256 = $2 WHERE id = $1`, stale.ID, strings.Repeat("0", 64))
	ownTask := task("Own", own.ID)
	orphan := task("Old check, nightly", old)
	before := inStep.ScriptSHA256
	if g, _ := f.svc.Get(f.ctx, admin, stale.ID); g == nil || !g.ScriptChanged || g.ScriptMissing {
		t.Fatalf("the task out of step before the upgrade: %+v", g)
	}

	// The upgrade: one script's text changes, one script is gone.
	next := []scriptlib.Script{builtinScript("linux.disk.space-check", "Disk space check", "df -hT\n")}
	if got := f.sync(next); got != (jobs.BuiltinSync{Updated: 1, Removed: 1, Repinned: 2, Orphaned: 1}) {
		t.Fatalf("the upgrade: %+v", got)
	}
	get := func(id uuid.UUID) *Task {
		t.Helper()
		g, err := f.svc.Get(f.ctx, admin, id)
		if err != nil {
			t.Fatal(err)
		}
		return g
	}
	now := get(inStep.ID)
	if now.ScriptSHA256 == before || now.ScriptChanged || now.ScriptMissing || now.ScriptName != "Disk space check" {
		t.Errorf("the task in step: pinned %s before, %+v now", before, now)
	}
	if g := get(paused.ID); g.ScriptSHA256 != now.ScriptSHA256 || g.ScriptChanged {
		t.Errorf("the paused task in step: %+v", g)
	}
	if g := get(stale.ID); g.ScriptSHA256 != strings.Repeat("0", 64) || !g.ScriptChanged {
		t.Errorf("the task that was out of step: %+v", g)
	}
	if g := get(canceled.ID); g.ScriptSHA256 != before {
		t.Errorf("the canceled task: %+v", g)
	}
	if g := get(ownTask.ID); g.ScriptSHA256 != own.SHA256 || g.ScriptChanged || g.ScriptMissing {
		t.Errorf("the task on an own script: %+v", g)
	}
	if g := get(orphan.ID); !g.ScriptMissing || g.ScriptChanged || g.ScriptName != "" || g.ScriptID == nil || *g.ScriptID != old {
		t.Errorf("the task whose script is gone: %+v", g)
	}
	// One record of the upgrade names the tasks it moved and the one it left
	// without a script.
	details := f.text(`SELECT details::text FROM audit_log WHERE action = 'script.builtin_sync' ORDER BY id DESC LIMIT 1`)
	for _, want := range []string{
		`"repinned": 2`, `"repinnedTasks": ["Disk check (Acme)", "Paused disk check (Acme)"]`,
		`"orphaned": 1`, `"orphanedTasks": ["Old check, nightly (Acme)"]`,
	} {
		if !strings.Contains(details, want) {
			t.Errorf("the upgrade's audit record lacks %s: %s", want, details)
		}
	}

	// The next occurrence: the task in step runs the new text; the others
	// say why they do not run.
	f.at = time.Date(2026, 1, 6, 8, 0, 5, 0, time.UTC)
	if err := f.svc.Fire(f.ctx); err != nil {
		t.Fatal(err)
	}
	r := f.runs(inStep.ID)
	if len(r) != 1 || r[0].State != RunSucceeded || len(r[0].JobIDs) != 1 {
		t.Fatalf("the task in step, after the upgrade: %+v", r)
	}
	if body := f.text(`SELECT j.body FROM jobs j JOIN job_runs r ON r.job_id = j.id WHERE j.id = $1 AND r.device_id = $2`, r[0].JobIDs[0], device); body != "df -hT\n" {
		t.Errorf("what the task ran: %q", body)
	}
	if r := f.runs(ownTask.ID); len(r) != 1 || r[0].State != RunSucceeded {
		t.Errorf("the task on an own script: %+v", r)
	}
	if r := f.runs(stale.ID); len(r) != 1 || r[0].State != RunFailed || !strings.Contains(r[0].Detail, "has changed since the task was saved") {
		t.Errorf("the task that was out of step: %+v", r)
	}
	if r := f.runs(orphan.ID); len(r) != 1 || r[0].State != RunFailed || strings.TrimSpace(r[0].Detail) != MissingScript || len(r[0].JobIDs) != 0 {
		t.Errorf("the task whose script is gone: %d runs, the first %+v", len(r), *r[0])
	}
	if r := f.runs(paused.ID); len(r) != 0 {
		t.Errorf("the paused task ran: %+v", r)
	}

	// An upgrade that changes a script's description and not its text moves
	// no pin, and the same library again does nothing at all.
	next[0].Description = "Another description."
	if got := f.sync(next); got != (jobs.BuiltinSync{Updated: 1}) {
		t.Errorf("a changed description: %+v", got)
	}
	if got := f.sync(next); got.Changed() || got.Repinned+got.Orphaned != 0 {
		t.Errorf("the same library again: %+v", got)
	}
	// Given another script, the task that lost its own runs again.
	if _, err := f.svc.Update(f.ctx, admin, orphan.ID, Patch{ScriptID: &check}); err != nil {
		t.Fatal(err)
	}
	if g := get(orphan.ID); g.ScriptMissing || g.ScriptChanged || g.ScriptName != "Disk space check" {
		t.Errorf("the task with its new script: %+v", g)
	}
}
