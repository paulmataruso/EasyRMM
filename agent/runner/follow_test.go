package runner

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

const meshAddr = "wss://mesh.example.com:443/agent.ashx"

// MeshAgent follows the address the heartbeat answer names, once in ten
// minutes, only with a key pinned, and not when it is there already
// (ADR-0061, slice 3).
func TestBeatFollowsMeshCentralsAddress(t *testing.T) {
	ctx := context.Background()
	s := &server{available: true, meshServer: meshAddr, meshSettings: "MeshServer=" + meshAddr}
	m := &mesh{installed: true, server: "wss://mesh.old.example.net:443/agent.ashx"}
	r := newRunner(t, s, m)
	if _, err := r.beat(ctx); err != nil {
		t.Fatal(err)
	}
	if m.retargets != 1 || m.server != meshAddr {
		t.Fatalf("MeshAgent = %+v", m)
	}
	// At the address already: nothing more.
	if _, err := r.beat(ctx); err != nil || m.retargets != 1 {
		t.Fatalf("again: %d %v", m.retargets, err)
	}

	// A failure waits out the interval before it is tried again.
	m2 := &mesh{installed: true, server: "other", retargetErr: errors.New("mshx")}
	r = newRunner(t, &server{available: true, meshServer: meshAddr}, m2)
	_, _ = r.beat(ctx)
	m2.retargetErr = nil
	_, _ = r.beat(ctx)
	if m2.retargets != 0 {
		t.Errorf("tried again within %v", MeshFollowEvery)
	}
	r.meshFollowAt = time.Now().Add(-MeshFollowEvery - time.Second)
	_, _ = r.beat(ctx)
	if m2.retargets != 1 {
		t.Errorf("did not try after the interval: %d", m2.retargets)
	}

	// No key pinned, or an answer that names nothing: nothing changes.
	m3 := &mesh{installed: true, server: "other"}
	r = newRunner(t, &server{available: true, meshServer: meshAddr}, m3)
	r.Keys = func() agentproto.Keys { return nil }
	_, _ = r.beat(ctx)
	m4 := &mesh{installed: true, server: "other"}
	r = newRunner(t, &server{available: true}, m4)
	_, _ = r.beat(ctx)
	if m3.retargets+m4.retargets != 0 {
		t.Errorf("changed without a key or a named address: %d %d", m3.retargets, m4.retargets)
	}
}

type fakeMove struct {
	nonce string
	got   *agentproto.SignedMove
	level int
	moved bool
}

func (f *fakeMove) Caps() []string { return []string{agentproto.CapMoveEasyRMM} }
func (f *fakeMove) Answered(_ context.Context, level int, nonce string, s *agentproto.SignedMove) bool {
	f.level, f.nonce, f.got = level, nonce, s
	return f.moved
}

// The heartbeat announces the capability, hands the answer's instruction and
// the request's nonce to the follower, and ends the run when it switched.
func TestBeatHandsMoveToTheFollower(t *testing.T) {
	ctx := context.Background()
	s := &server{protocol: 2, extra: `,"move":{"payload":"p","signature":"s"}`}
	r := newRunner(t, s, nil)
	f := &fakeMove{}
	r.Move = f
	if _, err := r.beat(ctx); err != nil {
		t.Fatal(err)
	}
	// The first heartbeat of a process does not yet know the server's level.
	if _, err := r.beat(ctx); err != nil {
		t.Fatal(err)
	}
	if f.got == nil || f.got.Payload != "p" || f.nonce == "" || f.level != 2 {
		t.Fatalf("follower got %+v", f)
	}
	caps := s.heartbeats[1].Caps
	if len(caps) == 0 || caps[len(caps)-1] != agentproto.CapMoveEasyRMM {
		t.Errorf("capability not announced: %v", caps)
	}
	f.moved = true
	if _, err := r.beat(ctx); !errors.Is(err, ErrMoved) {
		t.Errorf("after a switch: %v", err)
	}
}
