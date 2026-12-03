//go:build integration

package automation

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type fakeScripts struct {
	mu    sync.Mutex
	calls []uuid.UUID
	err   error
}

func (f *fakeScripts) RunScript(_ context.Context, _, device, _ uuid.UUID, _ []string) (uuid.UUID, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, device)
	return uuid.New(), f.err
}

type fakeMail struct {
	mu   sync.Mutex
	sent []string
}

func (f *fakeMail) SendNotification(_ context.Context, _ uuid.UUID, to []string, subject, _ string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.sent = append(f.sent, to[0]+": "+subject)
	return nil
}

type fakeAlerts struct{ suppressed []uuid.UUID }

func (f *fakeAlerts) Suppress(_ context.Context, id uuid.UUID) error {
	f.suppressed = append(f.suppressed, id)
	return nil
}

type fixture struct {
	t              *testing.T
	ctx            context.Context
	db             *database.DB
	svc            *Service
	eng            *Engine
	scripts        *fakeScripts
	mail           *fakeMail
	alerts         *fakeAlerts
	acme, globex   uuid.UUID
	hq, group      uuid.UUID
	admin, outside access.Caller
	reader         access.Caller
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB, scripts: &fakeScripts{}, mail: &fakeMail{}, alerts: &fakeAlerts{}}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	al := audit.New(inst.DB, nil)
	f.svc = New(inst.DB, al)
	f.eng = NewEngine(inst.DB, al, Deps{Scripts: f.scripts, Mail: f.mail, Alerts: f.alerts}, log)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.group = f.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Servers') RETURNING id`, f.acme, f.hq)
	f.globex = f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	f.admin = f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.outside = f.user("other@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	f.reader = f.user("reader@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	return f
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

func (f *fixture) device(name, platform string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at)
		VALUES ($1, $2, $3, $3, $4, $5, now()) RETURNING id`, f.acme, f.hq, name, platform, key)
}

func (f *fixture) workflow(name string, enabled bool, g WorkflowGraph) *Workflow {
	f.t.Helper()
	w, err := f.svc.Create(f.ctx, f.admin, Input{OrganizationID: f.acme, Name: name, Graph: &g, Enabled: enabled})
	if err != nil {
		f.t.Fatal(err)
	}
	return w
}

// branching: alert -> is it Windows? yes: tag "win" then mail; no: wait, then run a script.
func branching(group uuid.UUID) WorkflowGraph {
	return WorkflowGraph{
		Nodes: []Node{
			node("t", NodeTrigger, `{"kind":"alert"}`),
			node("c", NodeCondition, `{"kind":"platform","value":"windows"}`),
			node("tag", NodeAction, `{"kind":"add_tag","tag":"win"}`),
			node("mail", NodeAction, `{"kind":"send_email","to":["ops@example.com"],"subject":"{{deviceName}} {{alertKind}}"}`),
			node("wait", NodeDelay, `{"minutes":5}`),
			node("script", NodeAction, `{"kind":"run_script","scriptId":"`+uuid.NewString()+`"}`),
			node("move", NodeAction, `{"kind":"move_group","groupId":"`+group.String()+`"}`),
		},
		Edges: []Edge{
			{Source: "t", Target: "c"},
			{Source: "c", Target: "tag", Label: LabelTrue},
			{Source: "tag", Target: "mail"},
			{Source: "c", Target: "wait", Label: LabelFalse},
			{Source: "wait", Target: "script"},
			{Source: "script", Target: "move"},
		},
	}
}

func steps(r *Run) map[string]string {
	m := map[string]string{}
	for _, s := range r.Steps {
		m[s.NodeID] = s.State
	}
	return m
}

func TestCRUD(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Offline Windows", false, branching(f.group))
	if w.Enabled || len(w.Graph.Nodes) != 7 || !w.CanManage || w.CreatedBy == nil {
		t.Fatalf("created: %+v", w)
	}
	if _, err := f.svc.Create(f.ctx, f.admin, Input{OrganizationID: f.acme, Name: "offline windows"}); !errors.Is(err, apperr.ErrInvalid) && err == nil {
		t.Fatal("a duplicate name was accepted")
	}
	// Enabling needs a valid graph.
	bad := f.workflow("Draft", false, WorkflowGraph{Nodes: []Node{node("x", NodeAction, `{}`)}})
	if _, err := f.svc.SetEnabled(f.ctx, f.admin, bad.ID, true); err == nil {
		t.Fatal("an invalid workflow was enabled")
	}
	on, err := f.svc.SetEnabled(f.ctx, f.admin, w.ID, true)
	if err != nil || !on.Enabled {
		t.Fatalf("enable: %v %+v", err, on)
	}
	name := "Renamed"
	up, err := f.svc.Update(f.ctx, f.admin, w.ID, Patch{Name: &name})
	if err != nil || up.Name != name || len(up.Graph.Nodes) != 7 {
		t.Fatalf("update: %v %+v", err, up)
	}
	list, err := f.svc.List(f.ctx, f.admin, uuid.Nil)
	if err != nil || len(list) != 2 {
		t.Fatalf("list: %v %d", err, len(list))
	}

	// Read-only people read; others never see it.
	if _, err := f.svc.Get(f.ctx, f.reader, w.ID); err != nil {
		t.Fatalf("reader get: %v", err)
	}
	if _, err := f.svc.Update(f.ctx, f.reader, w.ID, Patch{Name: &name}); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("reader update: %v", err)
	}
	if _, err := f.svc.Create(f.ctx, f.reader, Input{OrganizationID: f.acme, Name: "x"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("reader create: %v", err)
	}
	if _, err := f.svc.Get(f.ctx, f.outside, w.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("outsider get: %v", err)
	}
	if l, _ := f.svc.List(f.ctx, f.outside, uuid.Nil); len(l) != 0 {
		t.Fatalf("outsider saw %d workflows", len(l))
	}
	if err := f.svc.Delete(f.ctx, f.outside, w.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("outsider delete: %v", err)
	}
	if err := f.svc.Delete(f.ctx, f.reader, w.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("reader delete: %v", err)
	}
	if err := f.svc.Delete(f.ctx, f.admin, w.ID); err != nil {
		t.Fatalf("delete: %v", err)
	}
	if _, err := f.svc.Get(f.ctx, f.admin, w.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("after delete: %v", err)
	}
	var n int
	f.exec(`SELECT 1`)
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action LIKE 'automation.%'`).Scan(&n)
	})
	if n < 5 {
		t.Fatalf("only %d automation audit records", n)
	}
}

func TestRowLevelSecurityOnExecutions(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("W", true, WorkflowGraph{Nodes: []Node{node("t", NodeTrigger, `{"kind":"manual"}`)}})
	id, err := f.eng.Execute(f.ctx, w, ManualEvent{Workflow: w.ID, Org: f.acme})
	if err != nil {
		t.Fatal(err)
	}
	// The runtime role under globex's scope sees none of it.
	var n int
	err = f.db.ReadTx(f.ctx, database.Scope{Orgs: []uuid.UUID{f.globex}}, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT (SELECT count(*) FROM automation_executions) + (SELECT count(*) FROM automation_execution_steps)
			+ (SELECT count(*) FROM automation_workflows)`).Scan(&n)
	})
	if err != nil || n != 0 {
		t.Fatalf("other organization saw %d rows (%v)", n, err)
	}
	if _, err := f.svc.GetRun(f.ctx, f.outside, id); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("outsider read the run: %v", err)
	}
	// And cannot write one for acme.
	err = f.db.InTx(f.ctx, database.Scope{Orgs: []uuid.UUID{f.globex}}, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO automation_executions (workflow_id, organization_id, trigger_event) VALUES ($1, $2, '{}')`, w.ID, f.acme)
		return err
	})
	if err == nil {
		t.Fatal("wrote an execution into another organization")
	}
}

func TestExecuteTrueBranch(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Branch", true, branching(f.group))
	dev := f.device("PC-1", "windows")
	id, err := f.eng.Execute(f.ctx, w, AlertEvent{AlertID: uuid.New(), Device: dev, Org: f.acme, AlertKind: "offline", Severity: "critical", AlertTitle: "Offline"})
	if err != nil {
		t.Fatal(err)
	}
	r, err := f.svc.GetRun(f.ctx, f.admin, id)
	if err != nil || r.State != StateCompleted || r.CompletedAt == nil {
		t.Fatalf("run: %v %+v", err, r)
	}
	got := steps(r)
	want := map[string]string{"t": "completed", "c": "completed", "tag": "completed", "mail": "completed", "wait": "skipped", "script": "skipped", "move": "skipped"}
	for k, v := range want {
		if got[k] != v {
			t.Errorf("step %s = %q, want %q (%v)", k, got[k], v, got)
		}
	}
	if len(f.scripts.calls) != 0 {
		t.Error("the false branch ran")
	}
	if len(f.mail.sent) != 1 || f.mail.sent[0] != "ops@example.com: PC-1 offline" {
		t.Errorf("mail: %v", f.mail.sent)
	}
	var tags int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM device_tags WHERE device_id = $1 AND tag = 'win'`, dev).Scan(&tags)
	})
	if tags != 1 {
		t.Error("tag not added")
	}
	for i, s := range r.Steps {
		if s.Seq != i+1 {
			t.Errorf("steps out of order: %+v", r.Steps)
		}
	}
}

func TestExecuteFalseBranchDelaysAndActs(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Branch", true, branching(f.group))
	dev := f.device("box-1", "linux")
	id, err := f.eng.Execute(f.ctx, w, AlertEvent{Device: dev, Org: f.acme, AlertKind: "cpu"})
	if err != nil {
		t.Fatal(err)
	}
	// The delay parks the run: nothing after it has happened yet.
	r, _ := f.svc.GetRun(f.ctx, f.admin, id)
	if got := steps(r); r.State != StateWaiting || got["wait"] != "waiting" || len(f.scripts.calls) != 0 {
		t.Fatalf("parked: %v (%s)", got, r.State)
	}
	if n, err := f.eng.Resume(f.ctx); err != nil || n != 0 {
		t.Fatalf("resumed before the delay was over: %d %v", n, err)
	}
	f.eng.now = func() time.Time { return time.Now().Add(6 * time.Minute) }
	if n, err := f.eng.Resume(f.ctx); err != nil || n != 1 {
		t.Fatalf("resume: %d %v", n, err)
	}
	f.eng.Wait()
	r, _ = f.svc.GetRun(f.ctx, f.admin, id)
	got := steps(r)
	if r.State != StateCompleted || got["wait"] != "completed" || got["script"] != "completed" || got["move"] != "completed" || got["tag"] != "skipped" || got["mail"] != "skipped" {
		t.Fatalf("steps: %v (%s)", got, r.State)
	}
	if len(f.scripts.calls) != 1 || f.scripts.calls[0] != dev {
		t.Errorf("script calls: %v", f.scripts.calls)
	}
	var g *uuid.UUID
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT device_group_id FROM devices WHERE id = $1`, dev).Scan(&g)
	})
	if g == nil || *g != f.group {
		t.Error("device not moved")
	}
}

func TestFailingActionStopsAndSkipsTheRest(t *testing.T) {
	f := newFixture(t)
	f.scripts.err = errors.New("no such script")
	w := f.workflow("Fails", true, branching(f.group))
	dev := f.device("box-2", "linux")
	id, err := f.eng.Execute(f.ctx, w, AlertEvent{Device: dev, Org: f.acme, AlertKind: "cpu"})
	if err != nil {
		t.Fatal(err)
	}
	f.eng.now = func() time.Time { return time.Now().Add(6 * time.Minute) }
	if n, err := f.eng.Resume(f.ctx); err != nil || n != 1 {
		t.Fatalf("resume: %d %v", n, err)
	}
	f.eng.Wait()
	r, _ := f.svc.GetRun(f.ctx, f.admin, id)
	got := steps(r)
	if r.State != StateFailed || r.Error == "" || got["script"] != "failed" || got["move"] != "skipped" || got["wait"] != "completed" {
		t.Fatalf("run: %s %q %v", r.State, r.Error, got)
	}
	for _, s := range r.Steps {
		if s.NodeID == "script" && s.Error != "no such script" {
			t.Errorf("step error %q", s.Error)
		}
	}
	var failures int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM audit_log WHERE action = 'automation.execute' AND outcome = 'failure'`).Scan(&failures)
	})
	if failures != 1 {
		t.Errorf("failure audit records: %d", failures)
	}
}

func TestActionNeedsADevice(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Sched", true, WorkflowGraph{
		Nodes: []Node{node("t", NodeTrigger, `{"kind":"schedule","cron":"* * * * *"}`), node("s", NodeAction, `{"kind":"run_script","scriptId":"`+uuid.NewString()+`"}`)},
		Edges: []Edge{{Source: "t", Target: "s"}},
	})
	_, err := f.eng.Execute(f.ctx, w, ScheduleEvent{Workflow: w.ID, Org: f.acme, At: time.Now()})
	if err == nil {
		t.Fatal("a deviceless run executed a script")
	}
}

func TestSuppressAlertAndRemoveTag(t *testing.T) {
	f := newFixture(t)
	dev := f.device("box-3", "linux")
	f.exec(`INSERT INTO device_tags (device_id, organization_id, tag) VALUES ($1, $2, 'noisy')`, dev, f.acme)
	f.workflow("Quiet", true, WorkflowGraph{
		Nodes: []Node{
			node("t", NodeTrigger, `{"kind":"alert","alertKind":"disk"}`),
			node("c", NodeCondition, `{"kind":"expression","expression":"tag == noisy && severity != critical"}`),
			node("q", NodeAction, `{"kind":"suppress_alert"}`),
			node("r", NodeAction, `{"kind":"remove_tag","tag":"noisy"}`),
		},
		Edges: []Edge{{Source: "t", Target: "c"}, {Source: "c", Target: "q", Label: LabelTrue}, {Source: "q", Target: "r"}},
	})
	alert := uuid.New()
	ids, err := f.eng.Handle(f.ctx, AlertEvent{AlertID: alert, Device: dev, Org: f.acme, AlertKind: "disk", Severity: "warning"})
	if err != nil || len(ids) != 1 {
		t.Fatalf("handle: %v %v", ids, err)
	}
	if len(f.alerts.suppressed) != 1 || f.alerts.suppressed[0] != alert {
		t.Errorf("suppressed: %v", f.alerts.suppressed)
	}
	// A critical one is not suppressed; a CPU alert does not match the trigger.
	ids, _ = f.eng.Handle(f.ctx, AlertEvent{AlertID: uuid.New(), Device: dev, Org: f.acme, AlertKind: "disk", Severity: "critical"})
	if len(ids) != 1 || len(f.alerts.suppressed) != 1 {
		t.Errorf("critical alert: %v %v", ids, f.alerts.suppressed)
	}
	ids, _ = f.eng.Handle(f.ctx, AlertEvent{AlertID: uuid.New(), Device: dev, Org: f.acme, AlertKind: "cpu"})
	if len(ids) != 0 {
		t.Errorf("a cpu alert ran the disk workflow")
	}
}

func TestHandleSkipsDisabledAndOtherOrganizations(t *testing.T) {
	f := newFixture(t)
	g := WorkflowGraph{Nodes: []Node{node("t", NodeTrigger, `{"kind":"device_added"}`)}}
	off := f.workflow("Off", false, g)
	on := f.workflow("On", true, g)
	_ = off
	ids, err := f.eng.Handle(f.ctx, DeviceEvent{Type: EventDeviceAdded, Org: f.acme, Device: f.device("d", "linux")})
	if err != nil || len(ids) != 1 {
		t.Fatalf("handle: %v %v", ids, err)
	}
	r, _ := f.svc.GetRun(f.ctx, f.admin, ids[0])
	if r.WorkflowID != on.ID {
		t.Error("the disabled workflow ran")
	}
	if ids, _ := f.eng.Handle(f.ctx, DeviceEvent{Type: EventDeviceAdded, Org: f.globex}); len(ids) != 0 {
		t.Error("another organization's event ran acme's workflow")
	}
}

func TestDeviceOfAnotherOrganizationIsRefused(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("W", true, WorkflowGraph{
		Nodes: []Node{node("t", NodeTrigger, `{"kind":"alert"}`), node("a", NodeAction, `{"kind":"add_tag","tag":"x"}`)},
		Edges: []Edge{{Source: "t", Target: "a"}},
	})
	_, err := f.eng.Execute(f.ctx, w, AlertEvent{Device: uuid.New(), Org: f.acme, AlertKind: "cpu"})
	if err == nil {
		t.Fatal("tagged a device that is not the organization's")
	}
}

func TestRunManualAndListing(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Manual", true, WorkflowGraph{
		Nodes: []Node{node("t", NodeTrigger, `{"kind":"manual"}`), node("a", NodeAction, `{"kind":"add_tag","tag":"hand"}`)},
		Edges: []Edge{{Source: "t", Target: "a"}},
	})
	dev := f.device("m", "linux")
	if _, err := f.eng.RunManual(f.ctx, f.reader, w.ID, dev); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("reader ran it: %v", err)
	}
	if _, err := f.eng.RunManual(f.ctx, f.outside, w.ID, dev); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("outsider ran it: %v", err)
	}
	if _, err := f.eng.RunManual(f.ctx, f.admin, w.ID, uuid.New()); err == nil {
		t.Fatal("ran against an unknown device")
	}
	id, err := f.eng.RunManual(f.ctx, f.admin, w.ID, dev)
	if err != nil {
		t.Fatal(err)
	}
	f.eng.Wait()
	r, err := f.svc.GetRun(f.ctx, f.admin, id)
	if err != nil || r.State != StateCompleted || r.TriggerEvent["kind"] != "manual" || r.TriggerEvent["by"] != "admin@example.com" {
		t.Fatalf("run: %v %+v", err, r)
	}
	runs, err := f.svc.ListRuns(f.ctx, f.admin, w.ID, 10)
	if err != nil || len(runs) != 1 || runs[0].WorkflowName != "Manual" {
		t.Fatalf("list: %v %+v", err, runs)
	}
	if _, err := f.svc.ListRuns(f.ctx, f.outside, w.ID, 10); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("outsider listed: %v", err)
	}
	// An invalid graph cannot be run by hand.
	bad := f.workflow("Bad", false, WorkflowGraph{})
	if _, err := f.eng.RunManual(f.ctx, f.admin, bad.ID, uuid.Nil); err == nil {
		t.Fatal("ran an empty workflow")
	}
}

func TestScheduleFiresOncePerMinute(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Nightly", true, WorkflowGraph{Nodes: []Node{node("t", NodeTrigger, `{"kind":"schedule","cron":"30 2 * * *"}`)}})
	f.workflow("Other", true, WorkflowGraph{Nodes: []Node{node("t", NodeTrigger, `{"kind":"schedule","cron":"0 0 * * *"}`)}})
	at := time.Date(2026, 11, 28, 2, 30, 0, 0, time.UTC)
	f.eng.fireSchedules(f.ctx, at)
	f.eng.fireSchedules(f.ctx, at.Add(10*time.Second)) // a second server in the same minute
	f.eng.Wait()
	runs, _ := f.svc.ListRuns(f.ctx, f.admin, w.ID, 10)
	if len(runs) != 1 || runs[0].State != StateCompleted || runs[0].TriggerEvent["scheduledFor"] != "2026-11-28T02:30:00Z" {
		t.Fatalf("runs: %+v", runs)
	}
	f.eng.fireSchedules(f.ctx, at.Add(time.Minute))
	f.eng.Wait()
	if runs, _ := f.svc.ListRuns(f.ctx, f.admin, w.ID, 10); len(runs) != 1 {
		t.Fatalf("fired in a minute that is not due: %d", len(runs))
	}
}

func TestSweepFailsStaleExecutions(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("W", true, WorkflowGraph{Nodes: []Node{node("t", NodeTrigger, `{"kind":"manual"}`)}})
	stale := f.id(`INSERT INTO automation_executions (workflow_id, organization_id, trigger_event, started_at)
		VALUES ($1, $2, '{}', now() - interval '5 hours') RETURNING id`, w.ID, f.acme)
	f.exec(`INSERT INTO automation_execution_steps (execution_id, seq, node_id, node_type, state) VALUES ($1, 1, 't', 'trigger', 'running')`, stale)
	fresh := f.id(`INSERT INTO automation_executions (workflow_id, organization_id, trigger_event) VALUES ($1, $2, '{}') RETURNING id`, w.ID, f.acme)
	n, err := f.eng.Sweep(f.ctx)
	if err != nil || n != 1 {
		t.Fatalf("sweep: %d %v", n, err)
	}
	r, _ := f.svc.GetRun(f.ctx, f.admin, stale)
	if r.State != StateFailed || r.Steps[0].State != StateFailed {
		t.Errorf("stale run: %+v", r)
	}
	if r, _ := f.svc.GetRun(f.ctx, f.admin, fresh); r.State != StateRunning {
		t.Errorf("fresh run: %s", r.State)
	}
}

func TestGraphRoundTrip(t *testing.T) {
	f := newFixture(t)
	g := branching(f.group)
	g.Nodes[1].Position = Position{X: 120.5, Y: 40}
	w := f.workflow("Round", false, g)
	back, err := f.svc.Get(f.ctx, f.admin, w.ID)
	if err != nil {
		t.Fatal(err)
	}
	if back.Graph.Nodes[1].Position != (Position{X: 120.5, Y: 40}) || len(back.Graph.Edges) != 6 {
		t.Fatalf("graph changed: %+v", back.Graph)
	}
	var cfg map[string]any
	if err := json.Unmarshal(back.Graph.Nodes[1].Config, &cfg); err != nil || cfg["kind"] != "platform" {
		t.Fatalf("config: %v %v", cfg, err)
	}
}
