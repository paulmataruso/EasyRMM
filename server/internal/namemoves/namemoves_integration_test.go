//go:build integration

package namemoves

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
	"github.com/paulmataruso/easyrmm/server/internal/updater"
)

func TestStartBackAndTheHoldFile(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	hold := t.TempDir()
	clock := time.Date(2026, 11, 28, 10, 0, 0, 0, time.UTC)
	s := New(Deps{DB: db, HoldDir: hold, Now: func() time.Time { return clock },
		Served: func(o string) bool { return o == b || o == c }})
	sys := audit.Actor{Type: audit.ActorSystem}
	env := Pair{Console: a, Mesh: "https://mesh.old.example.net"}

	// Only an address the server serves agents on, and not the one in use.
	if _, err := s.Start(ctx, sys, env, Pair{Console: "https://else.example.com"}, "host"); !errors.Is(err, ErrNotServed) {
		t.Errorf("an address not served: %v", err)
	}
	if _, err := s.Start(ctx, sys, env, Pair{Console: "http://rmm.example.com"}, "host"); !errors.Is(err, ErrInvalid) {
		t.Errorf("plain http: %v", err)
	}
	if _, err := s.Back(ctx, sys); !errors.Is(err, ErrNothing) {
		t.Errorf("moving back with no move: %v", err)
	}

	// A step is refused while the updater's hold file exists, and nothing is written.
	hf := filepath.Join(hold, updater.HoldFile)
	if err := os.WriteFile(hf, nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "host"); !errors.Is(err, ErrHeld) {
		t.Errorf("start under a hold: %v", err)
	}
	if moves, _ := s.List(ctx); len(moves) != 0 {
		t.Fatalf("a refused step wrote %d rows", len(moves))
	}
	_ = os.Remove(hf)

	m, err := s.Start(ctx, sys, env, Pair{Console: "HTTPS://rmm.example.com:443", Mesh: "https://mesh.rmm.example.com"}, "host")
	if err != nil {
		t.Fatal(err)
	}
	if m.From.Console != a || m.To.Console != b || m.Generation != clock.UnixMilli() {
		t.Errorf("move %+v", m)
	}
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "host"); !errors.Is(err, ErrSame) {
		t.Errorf("a second move to the same name: %v", err)
	}
	moves, primary, err := s.Status(ctx, env)
	if err != nil || len(moves) != 1 || primary.Console != b {
		t.Fatalf("status %v %v %v", moves, primary, err)
	}
	if to, _, ok, err := s.TargetFor(ctx, a); err != nil || !ok || to != b {
		t.Errorf("target for the old name: %v %v %v", to, ok, err)
	}

	// Moving back takes a new generation, never an older one even if the
	// clock is behind, and reverses the primary.
	clock = clock.Add(-time.Hour)
	back, err := s.Back(ctx, sys)
	if err != nil {
		t.Fatal(err)
	}
	if back.Generation != m.Generation+1 {
		t.Errorf("generation %d after %d", back.Generation, m.Generation)
	}
	moves, primary, _ = s.Status(ctx, env)
	if primary.Console != a || moves[0].MovedBack == nil || Generation(moves) != back.Generation {
		t.Errorf("after moving back: %+v %v", moves, primary)
	}
	if to, _, ok, _ := s.TargetFor(ctx, b); !ok || to != a {
		t.Errorf("target for the new name after moving back: %v %v", to, ok)
	}
	if _, err := s.Back(ctx, sys); !errors.Is(err, ErrNothing) {
		t.Errorf("moving back twice: %v", err)
	}
}
