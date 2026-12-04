package move

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// epRig is a device whose EasyPatch agent is at an address of its own.
type epRig struct {
	*rig
	status *agentproto.EasyPatchAgent
	set    []string
	setErr error
	done   int
	em     *EasyPatchMover
}

func newEPRig(t *testing.T) *epRig {
	r := &epRig{rig: newRig(t)}
	r.status = &agentproto.EasyPatchAgent{Status: "Active", ServerURL: "https://old.example.com/",
		Capabilities: []string{agentproto.EasyPatchCapSetServer}}
	r.em = &EasyPatchMover{
		Status: func(context.Context) *agentproto.EasyPatchAgent { return r.status },
		SetServer: func(_ context.Context, to string) error {
			r.set = append(r.set, to)
			if r.setErr == nil {
				r.status.ServerURL = to
			}
			return r.setErr
		},
		Check:    r.m.Check,
		Report:   r.m.Report,
		Server:   func() string { return r.m.Config.Server },
		Finished: func() { r.done++ },
	}
	return r
}

func TestEasyPatchMoverChecksFirstAndReportsToEasyRMM(t *testing.T) {
	ctx := context.Background()
	r := newEPRig(t)

	r.fail["https://new.example.com"] = errors.New("no answer")
	if err := r.em.Move(ctx, agentproto.MoveInstruction, "https://new.example.com"); err == nil {
		t.Fatal("moved on a failed check")
	}
	if len(r.set) != 0 {
		t.Fatalf("set-server ran after a failed check: %v", r.set)
	}
	// A failure is reported about the EasyPatch agent, to EasyRMM's address.
	if len(r.sent) != 1 || r.sent[0].address != "https://old.example.com" || r.sent[0].report.Agent != agentproto.MoveAgentEasyPatch ||
		r.sent[0].report.Moved || r.sent[0].report.Error == "" {
		t.Fatalf("report: %+v", r.sent)
	}

	delete(r.fail, "https://new.example.com")
	r.setErr = errors.New("the engine did not accept it")
	if err := r.em.Move(ctx, agentproto.MoveInstruction, "https://new.example.com"); err == nil {
		t.Fatal("moved although set-server failed")
	}
	if r.done != 0 || r.sent[1].report.Moved {
		t.Errorf("a failed set-server counted: done %d, %+v", r.done, r.sent[1])
	}

	r.setErr = nil
	if err := r.em.Move(ctx, agentproto.MoveInstruction, "https://new.example.com"); err != nil {
		t.Fatal(err)
	}
	if len(r.set) != 2 || r.set[1] != "https://new.example.com" || r.done != 1 {
		t.Errorf("set-server %v, finished %d", r.set, r.done)
	}
	if last := r.sent[len(r.sent)-1].report; !last.Moved || last.From != "https://old.example.com" || last.Agent != agentproto.MoveAgentEasyPatch {
		t.Errorf("success report: %+v", last)
	}
	// EasyRMM's own agent did not move.
	if r.server() != "https://old.example.com" {
		t.Errorf("EasyRMM's agent moved to %s", r.server())
	}
	if err := r.em.Move(ctx, agentproto.MoveInstruction, "https://new.example.com"); !errors.Is(err, ErrSame) {
		t.Errorf("a move to where it is: %v", err)
	}
}

func TestEasyPatchMoverRefusesWhatCannotMove(t *testing.T) {
	ctx := context.Background()
	r := newEPRig(t)
	for name, st := range map[string]*agentproto.EasyPatchAgent{
		"not installed":     nil,
		"not enrolled":      {Status: "NotEnrolled"},
		"no set-server yet": {Status: "Active", ServerURL: "https://old.example.com"},
	} {
		r.status = st
		if err := r.em.Move(ctx, agentproto.MoveInstruction, "https://new.example.com"); err == nil {
			t.Errorf("%s: moved", name)
		}
	}
	if len(r.set) != 0 || len(r.check) != 0 {
		t.Errorf("reached the check or set-server: %v %v", r.check, r.set)
	}
	r.status = &agentproto.EasyPatchAgent{Status: "Active", ServerURL: "https://old.example.com",
		Capabilities: []string{agentproto.EasyPatchCapSetServer}}
	if err := r.em.Move(ctx, agentproto.MoveInstruction, "http://new.example.com"); err == nil {
		t.Error("moved to plain http")
	}
}

func TestEasyPatchMoverWaitsForRunningWork(t *testing.T) {
	r := newEPRig(t)
	busy := 2
	r.em.Busy = func() bool { busy--; return busy >= 0 }
	r.em.Poll = time.Millisecond
	if err := r.em.Move(context.Background(), agentproto.MoveInstruction, "https://new.example.com"); err != nil {
		t.Fatal(err)
	}
	if busy >= 0 || len(r.set) != 1 {
		t.Errorf("did not wait: busy %d, set %v", busy, r.set)
	}
}

func TestFollowerMovesTheEasyPatchAgentOnInstruction(t *testing.T) {
	ctx := context.Background()
	r := newEPRig(t)
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	now := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	var recorded []string
	f := &Follower{
		DeviceID: "d1", Mover: r.m, EasyPatch: r.em, Now: func() time.Time { return now },
		Keys:   func() agentproto.Keys { return agentproto.Keys{pub} },
		Record: func(kind, id, _ string) { recorded = append(recorded, kind+":"+id) },
	}
	if len(f.Caps()) != 2 || f.Caps()[1] != agentproto.CapMoveEasyPatch {
		t.Errorf("caps %v", f.Caps())
	}
	sign := func(mut func(*agentproto.MovePayload)) *agentproto.SignedMove {
		p := agentproto.MovePayload{V: 1, ID: "e1", DeviceID: "d1", Agent: agentproto.MoveAgentEasyPatch,
			From: "https://old.example.com", To: "https://new.example.com", Nonce: "n1", IssuedAt: now}
		if mut != nil {
			mut(&p)
		}
		s, err := agentproto.SignMove(priv, p)
		if err != nil {
			t.Fatal(err)
		}
		return &s
	}

	// Refusals: the nonce, the device, the EasyPatch agent's own address.
	f.Answered(ctx, 2, "other", sign(nil))
	f.Answered(ctx, 2, "n1", sign(func(p *agentproto.MovePayload) { p.DeviceID = "d2" }))
	f.Answered(ctx, 2, "n1", sign(func(p *agentproto.MovePayload) { p.From = "https://else.example.com" }))
	if len(r.check) != 0 || len(r.set) != 0 || len(recorded) != 0 {
		t.Fatalf("a refused instruction was carried out: %v %v %v", r.check, r.set, recorded)
	}

	// A failure waits an hour; the move itself never restarts EasyRMM's agent.
	r.setErr = errors.New("no")
	if f.Answered(ctx, 2, "n1", sign(nil)) {
		t.Fatal("asked EasyRMM's agent to restart")
	}
	f.Answered(ctx, 2, "n1", sign(nil))
	if len(r.set) != 1 {
		t.Errorf("tried the same instruction again at once: %v", r.set)
	}
	now = now.Add(RetryAfter + time.Second)
	r.setErr = nil
	if f.Answered(ctx, 2, "n1", sign(nil)) {
		t.Fatal("asked EasyRMM's agent to restart")
	}
	if len(r.set) != 2 || r.status.ServerURL != "https://new.example.com" || r.server() != "https://old.example.com" {
		t.Errorf("set %v, easypatch at %s, easyrmm at %s", r.set, r.status.ServerURL, r.server())
	}
	if len(recorded) == 0 || recorded[0] != "move:e1" {
		t.Errorf("instruction log %v", recorded)
	}

	// An agent that does not move the EasyPatch agent takes no such instruction.
	f.EasyPatch = nil
	if len(f.Caps()) != 1 {
		t.Errorf("caps %v", f.Caps())
	}
	f.Answered(ctx, 2, "n1", sign(func(p *agentproto.MovePayload) { p.ID = "e2" }))
}

func TestFollowEasyPatchAfterTheAgentsOwnMove(t *testing.T) {
	ctx := context.Background()
	r := newEPRig(t)
	f := &Follower{DeviceID: "d1", Mover: r.m, EasyPatch: r.em, Keys: func() agentproto.Keys { return nil }}

	// An agent that never moved has nothing to follow.
	f.FollowEasyPatch(ctx)
	if len(r.set) != 0 {
		t.Fatalf("moved with no move: %v", r.set)
	}
	if err := r.m.Move(ctx, agentproto.MoveSetServer, "https://new.example.com"); err != nil {
		t.Fatal(err)
	}
	// The EasyPatch agent is on the address EasyRMM's agent left: it follows.
	f.FollowEasyPatch(ctx)
	if len(r.set) != 1 || r.set[0] != "https://new.example.com" {
		t.Fatalf("set-server %v", r.set)
	}
	if last := r.sent[len(r.sent)-1].report; last.Kind != agentproto.MoveFollow || last.Agent != agentproto.MoveAgentEasyPatch || !last.Moved {
		t.Errorf("report %+v", last)
	}
	// Once it is there, there is nothing more to do; and an EasyPatch agent on
	// an address of its own (an imported EasyPatch) is left alone.
	f.FollowEasyPatch(ctx)
	r.status.ServerURL = "https://patch.example.org"
	f.FollowEasyPatch(ctx)
	if len(r.set) != 1 {
		t.Errorf("set-server ran again: %v", r.set)
	}
	// Without the capability it does not try.
	r.status = &agentproto.EasyPatchAgent{Status: "Active", ServerURL: "https://old.example.com"}
	f.FollowEasyPatch(ctx)
	if len(r.set) != 1 {
		t.Errorf("an agent that cannot move was moved: %v", r.set)
	}
}
