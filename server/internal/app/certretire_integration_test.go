//go:build integration

package app

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"slices"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/namemoves"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type retireSink struct{ names []string }

func (r *retireSink) SetRetired(n []string) { r.names = n }

// Step 5 stops the renewal of the old name's certificate, unless a security
// key is still registered under that name (ADR-0061). MeshCentral's name
// stays active until step 2, so it is never retired by step 5 alone.
func TestCertRetirerFollowsStepFive(t *testing.T) {
	ctx := context.Background()
	db := testdb.New(t).DB
	env := namemoves.Pair{Console: "https://old.example.test", Mesh: "https://mesh.old.example.test"}
	to := namemoves.Pair{Console: "https://new.example.test", Mesh: "https://mesh.new.example.test"}
	svc := namemoves.New(namemoves.Deps{DB: db, Env: env, Served: func(string) bool { return true }})
	sys := audit.Actor{Type: audit.ActorSystem}
	keys := map[string]bool{}
	r := &certRetirer{moves: svc, env: env, tls: &retireSink{}, log: slog.New(slog.NewTextHandler(io.Discard, nil)),
		keys: func(_ context.Context, h string) (bool, error) { return keys[h], nil }}

	got := func() []string {
		t.Helper()
		out, err := r.retired(ctx)
		if err != nil {
			t.Fatal(err)
		}
		slices.Sort(out)
		return out
	}
	if len(got()) != 0 {
		t.Fatalf("retired before any move: %v", got())
	}
	if _, err := svc.Start(ctx, sys, env, to, "host"); err != nil {
		t.Fatal(err)
	}
	if _, err := svc.MoveRedirect(ctx, sys, true); err != nil {
		t.Fatal(err)
	}
	if len(got()) != 0 {
		t.Fatalf("retired before step 5: %v", got())
	}
	if _, err := svc.RemoveOld(ctx, sys, true); err != nil {
		t.Fatal(err)
	}
	if want := []string{"old.example.test"}; !slices.Equal(got(), want) {
		t.Fatalf("retired after step 5: %v, want %v", got(), want)
	}
	keys["old.example.test"] = true
	if len(got()) != 0 {
		t.Fatalf("a name with a key under it is kept: %v", got())
	}

	// Run applies the list at once and keeps going until its context ends.
	keys["old.example.test"] = false
	applied := make(retireChan, 1)
	r.tls = applied
	runCtx, stop := context.WithCancel(ctx)
	done := make(chan struct{})
	go func() { r.Run(runCtx); close(done) }()
	if names := <-applied; !slices.Equal(names, []string{"old.example.test"}) {
		t.Errorf("Run applied %v", names)
	}
	stop()
	<-done

	// A read that fails is logged and applies nothing.
	r.keys = func(context.Context, string) (bool, error) { return false, errors.New("the keys cannot be read") }
	if _, err := r.retired(ctx); err == nil {
		t.Error("a failed read of the keys was not an error")
	}
	gone, cancel := context.WithCancel(ctx)
	cancel()
	r.Run(gone)
	if len(applied) != 0 {
		t.Errorf("a failed read applied %v", <-applied)
	}
}

// retireChan hands each list Run applies to the test.
type retireChan chan []string

func (c retireChan) SetRetired(n []string) { c <- n }
