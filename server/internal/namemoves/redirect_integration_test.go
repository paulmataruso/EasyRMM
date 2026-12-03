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

// Step 4 waits for what Blockers lists, and Redirect anyway overrides it; the
// old name then sends browsers away until the move is moved back.
func TestMoveRedirectWaitsForBlockers(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	clock := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	env := Pair{Console: a}
	blockers := []string{"single sign-on through Entra has not completed a sign-in at rmm.example.com"}
	s := New(Deps{DB: db, Env: env, Now: func() time.Time { return clock }, Served: func(string) bool { return true },
		Blockers: func(context.Context, Pair) ([]string, error) { return blockers, nil }})
	sys := audit.Actor{Type: audit.ActorSystem}

	if _, err := s.MoveRedirect(ctx, sys, false); !errors.Is(err, ErrNoMove) {
		t.Errorf("step 4 with no move: %v", err)
	}
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "host"); err != nil {
		t.Fatal(err)
	}
	var blocked *BlockedError
	if _, err := s.MoveRedirect(ctx, sys, false); !errors.As(err, &blocked) || len(blocked.Reasons) != 1 {
		t.Fatalf("step 4 with a provider unconfirmed: %v", err)
	}
	if got, _ := s.Blocking(ctx, Pair{Console: b}); len(got) != 1 {
		t.Errorf("blocking: %v", got)
	}
	if _, ok := s.RedirectFor("old.example.net", "/x"); ok {
		t.Error("redirecting before step 4")
	}

	// Waits clear, or are overridden.
	blockers = nil
	if _, err := s.MoveRedirect(ctx, sys, false); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRedirect(ctx, sys, true); !errors.Is(err, ErrRedirected) {
		t.Errorf("step 4 twice: %v", err)
	}
	if to, ok := s.RedirectFor("old.example.net", "/devices?x=1"); !ok || to != b+"/devices?x=1" {
		t.Errorf("redirect: %q %v", to, ok)
	}
	if _, ok := s.RedirectFor("192.0.2.10", "/devices"); ok {
		t.Error("an IP address was redirected")
	}

	// Moved back, the old name serves again.
	if _, err := s.Back(ctx, sys); err != nil {
		t.Fatal(err)
	}
	if _, ok := s.RedirectFor("old.example.net", "/devices"); ok {
		t.Error("redirecting after the move was moved back")
	}

	// Overridden while a provider is unconfirmed.
	blockers = []string{"x"}
	if _, err := s.Start(ctx, sys, env, Pair{Console: b}, "host"); err != nil {
		t.Fatal(err)
	}
	if _, err := s.MoveRedirect(ctx, sys, true); err != nil {
		t.Errorf("redirect anyway: %v", err)
	}
}
