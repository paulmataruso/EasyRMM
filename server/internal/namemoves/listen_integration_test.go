//go:build integration

package namemoves

import (
	"context"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// A move started on one server reaches another's cached view at once, not
// after the cache expires.
func TestAMoveOnAnotherServerIsHeardAtOnce(t *testing.T) {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()
	db := testdb.New(t).DB
	env := Pair{Console: a}
	deps := Deps{DB: db, Env: env, Served: func(string) bool { return true }}
	listener, writer := New(deps), New(deps)
	go listener.Listen(ctx)

	deadline := time.Now().Add(10 * time.Second)
	for !listener.listening.Load() {
		if time.Now().After(deadline) {
			t.Fatal("the listener never connected")
		}
		time.Sleep(20 * time.Millisecond)
	}
	if _, err := listener.snapshot(ctx); err != nil { // fills the cache
		t.Fatal(err)
	}
	if _, err := writer.Start(ctx, audit.Actor{Type: audit.ActorSystem}, env, Pair{Console: b}, "host"); err != nil {
		t.Fatal(err)
	}
	for {
		rows, err := listener.snapshot(ctx)
		if err != nil {
			t.Fatal(err)
		}
		if len(rows) == 1 {
			break
		}
		if time.Now().After(deadline) {
			t.Fatal("the listener's view did not change after the notification")
		}
		time.Sleep(20 * time.Millisecond)
	}
}
