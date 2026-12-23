//go:build integration

package quickassist_test

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/quickassist"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func waitEvent(t *testing.T, ch <-chan quickassist.Event, sid uuid.UUID, state string) {
	t.Helper()
	timeout := time.After(5 * time.Second)
	for {
		select {
		case ev := <-ch:
			if ev.Session == sid && ev.State == state {
				return
			}
		case <-timeout:
			t.Fatalf("no %q event for the session", state)
		}
	}
}

// An ended session leaves the active list at once: the runner's first,
// report-less message ends it and tells the console's stream, and the report
// that follows sets the cleanup and revokes the key.
func TestRunnerEndsFirstThenReports(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	events, cancel, err := f.svc.Watch(f.ctx, tech, f.acme)
	if err != nil {
		t.Fatal(err)
	}
	defer cancel()
	other, cancelOther := f.svc.Subscribe(f.globe)
	defer cancelOther()

	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	sid, dev := uuid.MustParse(res.SessionID), uuid.MustParse(res.DeviceID)
	waitEvent(t, events, sid, quickassist.SessionRequested)
	if _, err := f.svc.Accept(f.ctx, tech, sid, "123456"); err != nil {
		t.Fatal(err)
	}
	waitEvent(t, events, sid, quickassist.SessionActive)

	// The runner hears of the accept: that is a step of the start.
	if st, err := f.svc.Status(f.ctx, dev); err != nil || st.State != quickassist.SessionActive {
		t.Fatalf("status: %+v %v", st, err)
	}
	node := strings.Repeat("ab", 48)
	if err := f.svc.SetMeshNode(f.ctx, dev, node, quickassist.MeshSteps{AllowAgoMs: 30000, DownloadStartedAgoMs: 20000, DownloadDoneAgoMs: 18000, MeshStartedMs: 900, NodeIDFoundMs: 1500}); err != nil {
		t.Fatal(err)
	}
	list, err := f.svc.ListSessions(f.ctx, tech, f.acme, []string{quickassist.SessionActive})
	if err != nil || len(list) != 1 {
		t.Fatalf("list: %v %v", list, err)
	}
	steps := list[0].Steps
	for _, k := range []string{quickassist.StepEnrolled, quickassist.StepAccepted, quickassist.StepRunnerTold, quickassist.StepAllowed, quickassist.StepDownloadStarted, quickassist.StepDownloadDone, quickassist.StepMeshStarted, quickassist.StepNodeIDFound, quickassist.StepNodeIDSeen} {
		if steps[k].IsZero() {
			t.Fatalf("step %s missing: %v", k, steps)
		}
	}
	if d := steps[quickassist.StepNodeIDFound].Sub(steps[quickassist.StepRunnerTold]); d != 1500*time.Millisecond {
		t.Fatalf("node id found %v after the runner was told", d)
	}
	if _, ok := steps[quickassist.StepNodeOnline]; ok {
		t.Fatal("node online before MeshCentral said so")
	}

	// First message: ending, no report.
	if err := f.svc.RunnerEnd(f.ctx, dev, f.ip(), "user", nil); err != nil {
		t.Fatal(err)
	}
	waitEvent(t, events, sid, quickassist.SessionEnded)
	gone, err := f.svc.ListSessions(f.ctx, tech, f.acme, []string{quickassist.SessionActive})
	if err != nil || len(gone) != 0 {
		t.Fatalf("still active: %v %v", gone, err)
	}
	ended, err := f.svc.ListSessions(f.ctx, tech, f.acme, []string{quickassist.SessionEnded})
	if err != nil || len(ended) != 1 || ended[0].EndReason != "user" || ended[0].Cleanup != "none" {
		t.Fatalf("ended list: %+v %v", ended, err)
	}
	if n := f.count(`SELECT count(*) FROM devices WHERE id = $1 AND agent_public_key IS NOT NULL`, res.DeviceID); n != 1 {
		t.Fatal("the key stopped before the report")
	}
	// A repeat of the first message changes nothing and is not audited twice.
	if err := f.svc.RunnerEnd(f.ctx, dev, f.ip(), "user", nil); err != nil {
		t.Fatal(err)
	}

	// Second message: the report.
	if err := f.svc.RunnerEnd(f.ctx, dev, f.ip(), "user", &quickassist.Cleanup{Result: "verified", ManifestSHA256: "ab"}); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND cleanup = 'verified' AND state = 'ended' AND end_reason = 'user'`, sid); n != 1 {
		t.Fatal("cleanup not recorded")
	}
	if n := f.count(`SELECT count(*) FROM devices WHERE id = $1 AND agent_public_key IS NULL`, res.DeviceID); n != 1 {
		t.Fatal("the key still works after the report")
	}
	got := f.actions("quickassist.session.")
	ends := 0
	for _, a := range got {
		if a == quickassist.ActionEnd+":success" {
			ends++
		}
	}
	if ends != 1 {
		t.Fatalf("end audited %d times: %v", ends, got)
	}
	select {
	case ev := <-other:
		t.Fatalf("another organization's stream got %+v", ev)
	default:
	}
}

// The technician's End is also at once, and the runner's later messages
// still land.
func TestTechnicianEndThenRunnerMessages(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	sid, dev := uuid.MustParse(res.SessionID), uuid.MustParse(res.DeviceID)
	if _, err := f.svc.Accept(f.ctx, tech, sid, "123456"); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.End(f.ctx, tech, sid); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.RunnerEnd(f.ctx, dev, f.ip(), "technician", nil); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.RunnerEnd(f.ctx, dev, f.ip(), "technician", &quickassist.Cleanup{Result: "residue"}); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND cleanup = 'residue' AND end_reason = 'technician'`, sid); n != 1 {
		t.Fatal("report not recorded")
	}
}

// The Direct engine reports its own step times; they are stored against the
// accept the runner heard of, and only for an active session.
func TestEngineStepsRecorded(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	sid, dev := uuid.MustParse(res.SessionID), uuid.MustParse(res.DeviceID)
	if err := f.svc.SetEngineSteps(f.ctx, dev, quickassist.EngineSteps{DirectFirstFrameMs: 700}); err == nil {
		t.Fatal("steps accepted before the session was active")
	}
	if _, err := f.svc.Accept(f.ctx, tech, sid, "123456"); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Status(f.ctx, dev); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.SetEngineSteps(f.ctx, dev, quickassist.EngineSteps{DirectStartedMs: 120, DirectFirstFrameMs: 700}); err != nil {
		t.Fatal(err)
	}
	// Nonsense times are dropped.
	if err := f.svc.SetEngineSteps(f.ctx, dev, quickassist.EngineSteps{DirectStartedMs: -5, DirectFirstFrameMs: 1 << 40}); err != nil {
		t.Fatal(err)
	}
	list, err := f.svc.ListSessions(f.ctx, tech, f.acme, []string{quickassist.SessionActive})
	if err != nil || len(list) != 1 {
		t.Fatalf("list: %v %v", list, err)
	}
	s := list[0].Steps
	if d := s[quickassist.StepDirectFirstFrame].Sub(s[quickassist.StepRunnerTold]); d != 700*time.Millisecond {
		t.Fatalf("first frame %v after the runner was told", d)
	}
	if d := s[quickassist.StepDirectStarted].Sub(s[quickassist.StepRunnerTold]); d != 120*time.Millisecond {
		t.Fatalf("started %v after the runner was told", d)
	}
}

// A waiting runner's poll is held until the technician accepts, and the
// answer then says so; nothing but the session's state ends the hold early.
func TestStatusWaitAnswersAtTheAccept(t *testing.T) {
	f := newFx(t)
	tech := f.user(rbac.RoleTechnician, f.acme)
	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	sid, dev := uuid.MustParse(res.SessionID), uuid.MustParse(res.DeviceID)

	// With no change the hold lasts the wait and the session still waits.
	began := time.Now()
	st, err := f.svc.StatusWait(f.ctx, dev, time.Second)
	if err != nil || st.State != quickassist.SessionRequested || time.Since(began) < time.Second {
		t.Fatalf("held: %+v %v after %v", st, err, time.Since(began))
	}

	got := make(chan string, 1)
	go func() {
		st, err := f.svc.StatusWait(f.ctx, dev, quickassist.MaxStatusWait)
		if err != nil {
			got <- err.Error()
			return
		}
		got <- st.State
	}()
	// A wrong code changes nothing for the runner.
	if _, err := f.svc.Accept(f.ctx, tech, sid, "000000"); err == nil {
		t.Fatal("a wrong code was accepted")
	}
	select {
	case s := <-got:
		t.Fatalf("answered before the accept: %s", s)
	case <-time.After(500 * time.Millisecond):
	}
	if _, err := f.svc.Accept(f.ctx, tech, sid, "123456"); err != nil {
		t.Fatal(err)
	}
	select {
	case s := <-got:
		if s != quickassist.SessionActive {
			t.Fatalf("state %s", s)
		}
	case <-time.After(3 * time.Second):
		t.Fatal("the accept did not end the hold")
	}

	// An active session is answered at once.
	began = time.Now()
	if _, err := f.svc.StatusWait(f.ctx, dev, quickassist.MaxStatusWait); err != nil || time.Since(began) > 3*time.Second {
		t.Fatalf("active: %v after %v", err, time.Since(began))
	}
	if _, err := f.svc.StatusWait(f.ctx, uuid.New(), time.Second); err == nil {
		t.Fatal("a device with no session was answered")
	}
}

// The node id asks for MeshCentral's devices to be read again, a new Quick
// Assist site asks for its group at once, and only the holder records that
// Connect was shown, after the computer is online.
func TestStartHooksAndConsoleReady(t *testing.T) {
	f := newFx(t)
	var sites, syncs int
	f.svc.OnSiteMade(func() { sites++ })
	f.svc.SetNodeSync(func() { syncs++ })
	tech := f.user(rbac.RoleTechnician, f.acme)
	other := f.user(rbac.RoleTechnician, f.acme)
	res, err := f.runner(f.oneTime(tech, f.acme).Token, "123456")
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.runner(f.oneTime(tech, f.acme).Token, "654321"); err != nil {
		t.Fatal(err)
	}
	if sites != 1 {
		t.Fatalf("site hook ran %d times", sites)
	}
	sid, dev := uuid.MustParse(res.SessionID), uuid.MustParse(res.DeviceID)
	if _, err := f.svc.Accept(f.ctx, tech, sid, "123456"); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.SetMeshNode(f.ctx, dev, strings.Repeat("cd", 48), quickassist.MeshSteps{AllowAgoMs: -1}); err != nil {
		t.Fatal(err)
	}
	if syncs != 1 {
		t.Fatalf("device sync asked %d times", syncs)
	}

	shown := `SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND jsonb_exists(step_times, 'consoleReady')`
	if err := f.svc.ConsoleReady(f.ctx, tech, sid); err != nil || f.count(shown, sid) != 0 {
		t.Fatalf("recorded before the computer was online: %v", err)
	}
	f.exec(`UPDATE quick_assist_sessions SET step_times = step_times || '{"nodeOnline":"2026-01-01T00:00:00Z"}' WHERE id = $1`, sid)
	if err := f.svc.ConsoleReady(f.ctx, other, sid); err == nil {
		t.Fatal("a technician who does not hold the session recorded it")
	}
	if err := f.svc.ConsoleReady(f.ctx, tech, sid); err != nil || f.count(shown, sid) != 1 {
		t.Fatalf("not recorded: %v", err)
	}
	if f.count(`SELECT count(*) FROM quick_assist_sessions WHERE id = $1 AND jsonb_exists(step_times, 'allowed')`, sid) != 0 {
		t.Fatal("a nonsense time was stored")
	}
}
