package quickassist

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/qaticket"
)

func TestNewEngineChoosesByID(t *testing.T) {
	for id, want := range map[string]string{"": EngineMesh, EngineMesh: EngineMesh, "unknown-future": EngineMesh, EngineDirect: EngineDirect} {
		if got := newEngine(id).ID(); got != want {
			t.Errorf("newEngine(%q) = %s, want %s", id, got, want)
		}
	}
}

func TestNoEngineDrivesTheSecureDesktop(t *testing.T) {
	for _, id := range []string{EngineMesh, EngineDirect} {
		if newEngine(id).Caps().SecureDesktop {
			t.Errorf("%s claims the secure desktop", id)
		}
	}
}

// An engine that cannot be prepared falls back to MeshAgent, and the server
// and the user are told why: never silently.
func TestPrepareEngineFallsBackAndSaysSo(t *testing.T) {
	var told atomic.Value
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == qaticket.PathFallback {
			told.Store(r.URL.Path)
		}
		w.WriteHeader(http.StatusNoContent)
	}))
	defer srv.Close()
	c, err := client.New(client.Options{Server: srv.URL, Version: "test"})
	if err != nil {
		t.Fatal(err)
	}
	_, key, _ := ed25519.GenerateKey(rand.Reader)
	c.SetIdentity("dev-1", key)
	var out bytes.Buffer
	env := &Env{Client: c, Opts: Options{Out: &out}}
	e := prepareWith(context.Background(), env, &broken{})
	if e.ID() != EngineMesh {
		t.Fatalf("engine %s, want the fallback", e.ID())
	}
	if told.Load() == nil {
		t.Error("the server was not told of the fallback")
	}
	if !strings.Contains(out.String(), "Using MeshAgent instead") {
		t.Errorf("the user was not told: %q", out.String())
	}
	// MeshAgent itself needs no fallback and says nothing.
	out.Reset()
	if e := prepareWith(context.Background(), env, &meshEngine{}); e.ID() != EngineMesh || out.Len() != 0 {
		t.Errorf("mesh: %s %q", e.ID(), out.String())
	}
}

// broken is an engine that cannot be prepared on this computer.
type broken struct{ directEngine }

func (*broken) Prepare(context.Context, *Env) error { return errUnavailable }
