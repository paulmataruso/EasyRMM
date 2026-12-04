//go:build integration

package namemoves

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// Step 2: MeshCentral moves to the move's remote access name, only after the
// move, only to a name on the console's site with a dot in it, never twice,
// and not within ten minutes of its last move or move back.
func TestMoveRemoteIsStepTwo(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	env := Pair{Console: a, Mesh: "https://mesh.old.example.net"}
	s := New(Deps{DB: db, Env: env, Now: func() time.Time { return clock }, Served: func(string) bool { return true }})
	sys := audit.Actor{Type: audit.ActorSystem}

	if _, err := s.MoveRemote(ctx, sys); !errors.Is(err, ErrNoMove) {
		t.Errorf("step 2 before step 1: %v", err)
	}
	// A move with no remote access name has no step 2.
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "host"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRemote(ctx, sys); !errors.Is(err, ErrNoMesh) {
		t.Errorf("a move with no mesh name: %v", err)
	}
	clock = clock.Add(time.Minute)
	if _, err := s.Back(ctx, sys); err != nil {
		t.Fatal(err)
	}
	// A name off the console's site, or one with no dot, is refused.
	for _, mesh := range []string{"https://mesh.other.example.org", "https://mesh"} {
		if _, err := s.Start(ctx, sys, env, Pair{Console: b, Mesh: mesh}, "host"); err != nil {
			t.Fatal(err)
		}
		if _, err := s.MoveRemote(ctx, sys); !errors.Is(err, ErrBadMesh) {
			t.Errorf("%s: %v", mesh, err)
		}
		clock = clock.Add(time.Minute)
		if _, err := s.Back(ctx, sys); err != nil {
			t.Fatal(err)
		}
	}

	m, err := s.Start(ctx, sys, env, Pair{Console: b, Mesh: "https://mesh.rmm.example.com"}, "host")
	if err != nil {
		t.Fatal(err)
	}
	moves, _ := s.List(ctx)
	if got := MeshActive(moves, env); got != env.Mesh {
		t.Fatalf("before step 2 MeshCentral is on %q", got)
	}
	if _, err := s.MoveRemote(ctx, sys); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRemote(ctx, sys); !errors.Is(err, ErrRemoteDone) {
		t.Errorf("step 2 twice: %v", err)
	}
	if got, _ := s.MeshActiveNow(); got != m.To.Mesh {
		t.Errorf("after step 2 MeshCentral is on %q", got)
	}
	// Its reversal waits ten minutes, as step 2 waits after a reversal.
	if _, err := s.Back(ctx, sys); !errors.Is(err, ErrTooSoon) {
		t.Errorf("moving back at once: %v", err)
	}
	clock = clock.Add(MeshGap)
	if _, err := s.Back(ctx, sys); err != nil {
		t.Fatalf("moving back after the gap: %v", err)
	}
	if got, _ := s.MeshActiveNow(); got != env.Mesh {
		t.Errorf("after moving back MeshCentral is on %q", got)
	}
	// The next step 2 waits ten minutes after that reversal.
	if _, err := s.Start(ctx, sys, env, Pair{Console: b, Mesh: "https://mesh.rmm.example.com"}, "host"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRemote(ctx, sys); !errors.Is(err, ErrTooSoon) {
		t.Errorf("step 2 right after a reversal: %v", err)
	}
	clock = clock.Add(MeshGap)
	if _, err := s.MoveRemote(ctx, sys); err != nil {
		t.Errorf("step 2 after the gap: %v", err)
	}
}
