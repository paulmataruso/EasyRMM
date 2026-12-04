package main

import (
	"bytes"
	"crypto/ed25519"
	"crypto/rand"
	"log/slog"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/agent/jobs"
	"github.com/paulmataruso/easyrmm/agent/state"
	"github.com/paulmataruso/easyrmm/agent/trust"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type memoryKeys struct{ cfg *state.Config }

func (m *memoryKeys) SaveConfig(c *state.Config) error { m.cfg = c; return nil }
func (m *memoryKeys) LoadKeyLog() state.KeyLog         { return state.KeyLog{} }
func (m *memoryKeys) SaveKeyLog(state.KeyLog) error    { return nil }

func newKey(t *testing.T) string {
	t.Helper()
	pub, _, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	return agentproto.EncodeKey(pub)
}

// The server's job key is pinned the first time it is seen, a key that cannot be used is logged, and
// a second, different key is never followed: the agent says so (once an hour) and keeps its own.
func TestPinJobKeyPinsOnceAndNeverFollowsAnother(t *testing.T) {
	h := newHarness(t)
	var logged bytes.Buffer
	h.e.log = slog.New(slog.NewTextHandler(&logged, nil))
	cfg := &state.Config{DeviceID: "dev-1"}
	ks := &trust.KeyStore{DeviceID: "dev-1", Install: "install", Config: cfg, Store: &memoryKeys{}}
	w := &jobs.Worker{}
	pin := h.e.pinJobKey(ks, w)

	pin("not base64 at all!", 1)
	if !strings.Contains(logged.String(), "cannot be used") || len(ks.Keys()) != 0 {
		t.Fatalf("a key that cannot be used: %s", logged.String())
	}
	first := newKey(t)
	pin(first, 1)
	if !strings.Contains(logged.String(), "pinned the server's job key") || len(ks.Keys()) != 1 {
		t.Fatalf("the first key: %s, %d keys", logged.String(), len(ks.Keys()))
	}
	logged.Reset()
	pin(first, 1) // the same key again: quiet
	if logged.Len() != 0 {
		t.Errorf("the same key again logged: %s", logged.String())
	}
	pin(newKey(t), 2)
	pin(newKey(t), 2) // within the hour: one warning only
	if n := strings.Count(logged.String(), "not one this agent trusts"); n != 1 || len(ks.Keys()) != 1 {
		t.Fatalf("another key: %d warnings, %d keys: %s", n, len(ks.Keys()), logged.String())
	}
}
