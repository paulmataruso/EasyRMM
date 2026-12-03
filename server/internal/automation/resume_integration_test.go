//go:build integration

package automation

import (
	"encoding/json"
	"io"
	"log/slog"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// waitThenScript: manual -> delay 10 minutes -> tag -> script.
func waitThenScript() WorkflowGraph {
	return WorkflowGraph{
		Nodes: []Node{
			node("t", NodeTrigger, `{"kind":"manual"}`),
			node("wait", NodeDelay, `{"minutes":10}`),
			node("tag", NodeAction, `{"kind":"add_tag","tag":"waited"}`),
			node("script", NodeAction, `{"kind":"run_script","scriptId":"`+uuid.NewString()+`"}`),
		},
		Edges: []Edge{{Source: "t", Target: "wait"}, {Source: "wait", Target: "tag"}, {Source: "tag", Target: "script"}},
	}
}

// secondServer is another engine on the same database, as a restarted or a
// second server is.
func (f *fixture) secondServer() (*Engine, *fakeScripts) {
	sc := &fakeScripts{}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	return NewEngine(f.db, audit.New(f.db, nil), Deps{Scripts: sc, Mail: f.mail, Alerts: f.alerts}, log), sc
}

func TestWaitingRunSurvivesARestartAndResumesOnce(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Waits", true, waitThenScript())
	dev := f.device("box-1", "linux")
	id, err := f.eng.RunManual(f.ctx, f.admin, w.ID, dev)
	if err != nil {
		t.Fatal(err)
	}
	f.eng.Wait()
	r, _ := f.svc.GetRun(f.ctx, f.admin, id)
	if r.State != StateWaiting {
		t.Fatalf("not waiting: %s", r.State)
	}

	// The server stops. Two servers start; their delay time has passed and
	// both try to resume at once.
	later := func() time.Time { return time.Now().Add(11 * time.Minute) }
	a, scriptsA := f.secondServer()
	b, scriptsB := f.secondServer()
	a.now, b.now = later, later
	var wg sync.WaitGroup
	var claimedTotal int
	var mu sync.Mutex
	for _, eng := range []*Engine{a, b} {
		wg.Add(1)
		go func() {
			defer wg.Done()
			n, err := eng.Resume(f.ctx)
			if err != nil {
				t.Error(err)
			}
			mu.Lock()
			claimedTotal += n
			mu.Unlock()
		}()
	}
	wg.Wait()
	a.Wait()
	b.Wait()
	if claimedTotal != 1 {
		t.Fatalf("the run was taken up %d times", claimedTotal)
	}
	if got := len(scriptsA.calls) + len(scriptsB.calls); got != 1 {
		t.Fatalf("the script ran %d times", got)
	}
	r, _ = f.svc.GetRun(f.ctx, f.admin, id)
	got := steps(r)
	if r.State != StateCompleted || got["wait"] != "completed" || got["tag"] != "completed" || got["script"] != "completed" {
		t.Fatalf("after resume: %v (%s)", got, r.State)
	}
	var tags int
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT count(*) FROM device_tags WHERE device_id = $1 AND tag = 'waited'`, dev).Scan(&tags)
	})
	if tags != 1 {
		t.Errorf("tag not added")
	}
	// Nothing is left to resume.
	if n, _ := a.Resume(f.ctx); n != 0 {
		t.Errorf("resumed again: %d", n)
	}
}

func TestResumeKeepsOtherBranchesAndSecondDelays(t *testing.T) {
	f := newFixture(t)
	g := WorkflowGraph{
		Nodes: []Node{
			node("t", NodeTrigger, `{"kind":"manual"}`),
			node("w1", NodeDelay, `{"minutes":1}`),
			node("w2", NodeDelay, `{"minutes":2}`),
			node("tag", NodeAction, `{"kind":"add_tag","tag":"side"}`),
			node("script", NodeAction, `{"kind":"run_script","scriptId":"`+uuid.NewString()+`"}`),
		},
		// After the first delay, a tag and a second delay in parallel.
		Edges: []Edge{{Source: "t", Target: "w1"}, {Source: "w1", Target: "w2"}, {Source: "w1", Target: "tag"}, {Source: "w2", Target: "script"}},
	}
	w := f.workflow("Two waits", true, g)
	dev := f.device("box-2", "linux")
	id, _ := f.eng.RunManual(f.ctx, f.admin, w.ID, dev)
	f.eng.Wait()
	clock := time.Now()
	f.eng.now = func() time.Time { return clock }
	for i := 0; i < 2; i++ {
		clock = clock.Add(3 * time.Minute)
		if n, err := f.eng.Resume(f.ctx); err != nil || n != 1 {
			t.Fatalf("resume %d: %d %v", i, n, err)
		}
		f.eng.Wait()
	}
	r, _ := f.svc.GetRun(f.ctx, f.admin, id)
	got := steps(r)
	if r.State != StateCompleted || got["tag"] != "completed" || got["w2"] != "completed" || got["script"] != "completed" || len(f.scripts.calls) != 1 {
		t.Fatalf("steps: %v (%s)", got, r.State)
	}
}

func TestResumeFailsARunWhoseWorkflowWasTurnedOff(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("Waits", true, waitThenScript())
	dev := f.device("box-3", "linux")
	id, _ := f.eng.RunManual(f.ctx, f.admin, w.ID, dev)
	f.eng.Wait()
	if _, err := f.svc.SetEnabled(f.ctx, f.admin, w.ID, false); err != nil {
		t.Fatal(err)
	}
	f.eng.now = func() time.Time { return time.Now().Add(11 * time.Minute) }
	if n, err := f.eng.Resume(f.ctx); err != nil || n != 1 {
		t.Fatalf("resume: %d %v", n, err)
	}
	f.eng.Wait()
	r, _ := f.svc.GetRun(f.ctx, f.admin, id)
	if r.State != StateFailed || len(f.scripts.calls) != 0 || steps(r)["wait"] != StateFailed {
		t.Fatalf("run: %s %v", r.State, steps(r))
	}
}

func TestEventFromRecordRoundTrips(t *testing.T) {
	org, dev, alert := uuid.New(), uuid.New(), uuid.New()
	for _, ev := range []Event{
		AlertEvent{AlertID: alert, Device: dev, Org: org, AlertKind: "cpu", Severity: "high", AlertTitle: "CPU"},
		ManualEvent{Workflow: uuid.New(), Org: org, Device: dev, By: "me"},
		ScheduleEvent{Workflow: uuid.New(), Org: org, At: time.Date(2026, 1, 2, 3, 4, 0, 0, time.UTC)},
		DeviceEvent{Type: EventDeviceOffline, Device: dev, Org: org},
	} {
		raw, _ := json.Marshal(eventRecord(ev))
		back, err := eventFromRecord(raw)
		if err != nil || back != ev {
			t.Errorf("%T: %v %+v", ev, err, back)
		}
	}
	if _, err := eventFromRecord([]byte(`{"kind":"nope"}`)); err == nil {
		t.Error("an unknown event was accepted")
	}
}

// ---------------------------------------------------------------------------
// Device events
// ---------------------------------------------------------------------------

func deviceFlow(kind string) WorkflowGraph {
	return WorkflowGraph{
		Nodes: []Node{
			node("t", NodeTrigger, `{"kind":"`+kind+`"}`),
			node("tag", NodeAction, `{"kind":"add_tag","tag":"`+kind+`"}`),
		},
		Edges: []Edge{{Source: "t", Target: "tag"}},
	}
}

func TestDeviceEventStartsAWorkflowWithThatTrigger(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("On offline", true, deviceFlow(EventDeviceOffline))
	other := f.workflow("On online", true, deviceFlow(EventDeviceOnline))
	dev := f.device("box-4", "linux")
	f.eng.Emit(DeviceEvent{Type: EventDeviceOffline, Device: dev, Org: f.acme})
	f.eng.Wait()
	runs, _ := f.svc.ListRuns(f.ctx, f.admin, w.ID, 10)
	if len(runs) != 1 || runs[0].State != StateCompleted {
		t.Fatalf("runs: %+v", runs)
	}
	if runs, _ := f.svc.ListRuns(f.ctx, f.admin, other.ID, 10); len(runs) != 0 {
		t.Fatalf("the online workflow ran on an offline event")
	}
}

func TestAnnounceOfflineSaysEachQuietDeviceOnce(t *testing.T) {
	f := newFixture(t)
	w := f.workflow("On offline", true, deviceFlow(EventDeviceOffline))
	quiet := f.device("quiet", "linux")
	live := f.device("live", "linux")
	old := f.device("old", "linux") // already quiet before announcing existed
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '5 minutes' WHERE id = $1`, quiet)
	f.exec(`UPDATE devices SET agent_online_until = now() + interval '5 minutes' WHERE id = $1`, live)
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '1 day', offline_announced_until = now() - interval '1 day' WHERE id = $1`, old)

	n, err := f.eng.AnnounceOffline(f.ctx)
	if err != nil || n != 1 {
		t.Fatalf("announced %d %v", n, err)
	}
	f.eng.Wait()
	runs, _ := f.svc.ListRuns(f.ctx, f.admin, w.ID, 10)
	if len(runs) != 1 || runs[0].State != StateCompleted {
		t.Fatalf("runs: %+v", runs)
	}
	if n, _ := f.eng.AnnounceOffline(f.ctx); n != 0 {
		t.Fatalf("announced again: %d", n)
	}
	// Back online and quiet again: announced anew.
	f.exec(`UPDATE devices SET agent_online_until = now() + interval '5 minutes' WHERE id = $1`, quiet)
	f.exec(`UPDATE devices SET agent_online_until = now() - interval '1 minute' WHERE id = $1`, quiet)
	if n, _ := f.eng.AnnounceOffline(f.ctx); n != 1 {
		t.Fatalf("second quiet spell: %d", n)
	}
	f.eng.Wait()
}
