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

func TestFollowerCarriesOutOnlyWhatVerifies(t *testing.T) {
	ctx := context.Background()
	r := newRig(t)
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	otherPub, _, _ := ed25519.GenerateKey(rand.Reader)
	now := time.Date(2026, 11, 28, 10, 0, 0, 0, time.UTC)
	var recorded []string
	f := &Follower{
		DeviceID: "d1", Mover: r.m, Now: func() time.Time { return now },
		Keys:   func() agentproto.Keys { return agentproto.Keys{pub} },
		Record: func(kind, id, _ string) { recorded = append(recorded, kind+":"+id) },
	}
	sign := func(mut func(*agentproto.MovePayload)) *agentproto.SignedMove {
		p := agentproto.MovePayload{V: 1, ID: "m1", DeviceID: "d1", Agent: agentproto.MoveAgentEasyRMM,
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

	// Nothing, an old server and every refusal change nothing.
	if f.Answered(ctx, 2, "n1", nil) || f.Answered(ctx, 1, "n1", sign(nil)) {
		t.Fatal("moved on nothing or on a level-1 server")
	}
	if f.Answered(ctx, 2, "other-nonce", sign(nil)) {
		t.Error("moved on another request's instruction")
	}
	if f.Answered(ctx, 2, "n1", sign(func(p *agentproto.MovePayload) { p.DeviceID = "d2" })) {
		t.Error("moved on another device's instruction")
	}
	if f.Answered(ctx, 2, "n1", sign(func(p *agentproto.MovePayload) { p.From = "https://else.example.com" })) {
		t.Error("moved from an address it is not at")
	}
	f.Keys = func() agentproto.Keys { return agentproto.Keys{otherPub} }
	if f.Answered(ctx, 2, "n1", sign(nil)) {
		t.Error("moved on a key it does not trust")
	}
	f.Keys = func() agentproto.Keys { return agentproto.Keys{pub} }
	if len(r.check) != 0 || len(recorded) != 0 || r.server() != "https://old.example.com" {
		t.Fatalf("a refused instruction reached the check: %v %v %s", r.check, recorded, r.server())
	}

	// A failed check leaves the agent where it was, and the same instruction
	// waits an hour; a new one does not.
	r.fail["https://new.example.com"] = errors.New("no answer")
	if f.Answered(ctx, 2, "n1", sign(nil)) {
		t.Fatal("moved with a failed check")
	}
	if f.Answered(ctx, 2, "n1", sign(nil)) || len(r.check) != 1 {
		t.Errorf("tried the same instruction again at once: %v", r.check)
	}
	if len(r.sent) != 1 || r.sent[0].report.Kind != agentproto.MoveInstruction || r.sent[0].report.Moved {
		t.Errorf("failure report: %+v", r.sent)
	}
	now = now.Add(RetryAfter + time.Second)
	delete(r.fail, "https://new.example.com")
	if !f.Answered(ctx, 2, "n1", sign(func(p *agentproto.MovePayload) { p.IssuedAt = now })) {
		t.Fatal("did not move when the check passes")
	}
	if r.server() != "https://new.example.com" {
		t.Errorf("agent.json names %q", r.server())
	}
	// The move's order is the server's time, so an older instruction is refused.
	prev, _ := r.store.LoadAddresses().Previous()
	if !prev.At.Equal(now) {
		t.Errorf("left at %v, want the instruction's %v", prev.At, now)
	}
	if len(recorded) == 0 || recorded[len(recorded)-1] != "move:m1" {
		t.Errorf("instruction log: %v", recorded)
	}
}
