package main

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"path/filepath"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/host"
)

// TestRepairInstallKeepsAnUpdatesNewBuildWhenTheServiceIsGone: an update left
// the new build in the program directory (update.json, starts 0, not yet
// confirmed) and the agent's service is gone. repair-install runs from the
// recovery copy, the previous build: it registers the service and starts it
// around the new build, which it must not overwrite. Asked again while the
// update is unconfirmed, the new build did not reach the server, so the
// previous build goes back.
func TestRepairInstallKeepsAnUpdatesNewBuildWhenTheServiceIsGone(t *testing.T) {
	linuxOnly(t)
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err != nil {
		t.Fatalf("install: %v", err)
	}
	h.e.isRoot, h.e.hasServices = func() bool { return true }, func() bool { return true }

	// The update put the new build in place, and the service is gone.
	newBuild := []byte("the new build of the agent")
	if err := os.WriteFile(h.e.paths.Binary(), newBuild, 0o755); err != nil { //nolint:gosec // a test program
		t.Fatal(err)
	}
	sum := sha256.Sum256(newBuild)
	m, err := json.Marshal(map[string]any{
		"id": "u1", "target": hex.EncodeToString(sum[:]), "version": "1.0.0-rc.41", "previous": "x",
		"previousVersion": "1.0.0-rc.39", "appliedAt": time.Now().UTC(), "starts": 0,
	})
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(h.e.store.Dir(), "update.json"), m, 0o600); err != nil {
		t.Fatal(err)
	}
	unit := filepath.Join(h.e.paths.Units(), host.AgentUnit)
	if err := os.Remove(unit); err != nil {
		t.Fatal(err)
	}

	h.calls = nil
	if err := h.run("repair-install"); err != nil {
		t.Fatalf("repair-install: %v", err)
	}
	if got, err := os.ReadFile(h.e.paths.Binary()); err != nil || string(got) != string(newBuild) {
		t.Errorf("the update's new build was replaced by the recovery copy: %q, %v", got, err)
	}
	if b, err := os.ReadFile(unit); err != nil || !strings.Contains(string(b), "ExecStart="+h.e.paths.Binary()+" run") {
		t.Errorf("the service was not registered again: %q, %v", b, err)
	}
	if !strings.Contains(strings.Join(h.calls, ";"), "systemctl enable --now easyrmm-agent.service") {
		t.Errorf("the service was not started: %v", h.calls)
	}
	if !strings.Contains(h.out.String(), "Left the build an update put in place") {
		t.Errorf("output = %q", h.out)
	}

	// The new build never reached the server: the previous build goes back.
	if err := h.run("repair-install"); err != nil {
		t.Fatalf("second repair-install: %v", err)
	}
	if got, err := os.ReadFile(h.e.paths.Binary()); err != nil || string(got) == string(newBuild) {
		t.Errorf("an unconfirmed new build stayed after a second repair: %v", err)
	}
}
