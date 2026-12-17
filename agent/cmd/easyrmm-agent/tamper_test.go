package main

import (
	"context"
	"crypto/ed25519"
	"encoding/base64"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/tamper"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// fakeTamperPlatform records what the removal paths ask of the machine.
type fakeTamperPlatform struct{ released int }

func (f *fakeTamperPlatform) Apply(context.Context) ([]tamper.Finding, error) { return nil, nil }
func (f *fakeTamperPlatform) Release(context.Context) error                   { f.released++; return nil }
func (f *fakeTamperPlatform) Actor(context.Context, time.Time) string         { return "" }

// protectedAgent enrolls the harness's agent and stores a gated policy for
// the code "org-code".
func protectedAgent(t *testing.T) (*harness, *removalServer, *fakeTamperPlatform, ed25519.PrivateKey) {
	t.Helper()
	linuxOnly(t)
	srv := newRemovalServer(t)
	h := newHarness(t)
	priv := enrolledForRemoval(t, h, srv)
	fp := &fakeTamperPlatform{}
	old := newTamperPlatform
	newTamperPlatform = func() tamper.Platform { return fp }
	t.Cleanup(func() { newTamperPlatform = old })
	salt := []byte("0123456789abcdef")
	err := tamper.Save(h.e.store.Dir(), tamper.Policy{
		Enabled: true, Salt: base64.StdEncoding.EncodeToString(salt),
		UninstallHash: tamper.Hash("org-code", salt), Params: agentproto.TamperParams,
	})
	if err != nil {
		t.Fatal(err)
	}
	return h, srv, fp, priv
}

func TestUninstallWithoutTheCodeIsRefusedAndReported(t *testing.T) {
	h, srv, fp, _ := protectedAgent(t)
	for _, args := range [][]string{{"uninstall"}, {"uninstall", "--code", "nope"}} {
		err := h.run(args...)
		if err == nil || !strings.Contains(err.Error(), "uninstall code") {
			t.Fatalf("%v: err = %v", args, err)
		}
	}
	if _, err := os.Stat(h.e.paths.State()); err != nil {
		t.Fatalf("removed anyway: %v", err)
	}
	srv.mu.Lock()
	defer srv.mu.Unlock()
	if len(srv.tampers) != 2 || srv.tampers[0].Kind != agentproto.TamperUninstallBlocked || srv.tampers[1].Kind != agentproto.TamperUninstallBlocked {
		t.Errorf("reports = %+v", srv.tampers)
	}
	if !strings.Contains(srv.tampers[0].Detail, "without") || !strings.Contains(srv.tampers[1].Detail, "wrong") {
		t.Errorf("details = %+v", srv.tampers)
	}
	if fp.released != 0 {
		t.Error("unlocked for a refused uninstall")
	}
}

func TestUninstallWithTheCodeUnlocksAndRemoves(t *testing.T) {
	h, _, fp, _ := protectedAgent(t)
	if err := h.run("uninstall", "--code", "org-code"); err != nil {
		t.Fatalf("uninstall: %v", err)
	}
	if fp.released != 1 {
		t.Errorf("released %d times", fp.released)
	}
	if _, err := os.Stat(h.e.paths.State()); !os.IsNotExist(err) {
		t.Error("state kept")
	}
}

// The server's own instruction never asks for the code.
func TestServerInstructedRemovalNeedsNoCode(t *testing.T) {
	h, srv, fp, priv := protectedAgent(t)
	file := saveInstruction(t, h, priv, "dev-42")
	if err := h.run("uninstall", "--removal", file); err != nil {
		t.Fatalf("uninstall: %v", err)
	}
	if fp.released != 1 {
		t.Errorf("released %d times", fp.released)
	}
	if got := srv.got(); len(got) != 1 || !got[0].Removed {
		t.Errorf("reports %+v", got)
	}
}

func TestPrepareUninstallClearsOnlyTheMSIRemovalThatFollows(t *testing.T) {
	h, _, fp, _ := protectedAgent(t)
	if err := h.run("prepare-uninstall", "--code", "wrong"); err == nil {
		t.Fatal("a wrong code was accepted")
	}
	// Without the check first, the package's removal is refused.
	if err := h.run("uninstall", "--package", "rpm"); err == nil {
		t.Fatal("the package removal ran without a code")
	}
	if err := h.run("prepare-uninstall", "--code", "org-code"); err != nil {
		t.Fatalf("prepare-uninstall: %v", err)
	}
	if fp.released != 1 || !tamper.Authorized(h.e.store.Dir(), time.Now()) {
		t.Errorf("released %d, authorized %v", fp.released, tamper.Authorized(h.e.store.Dir(), time.Now()))
	}
	if err := h.run("uninstall", "--package", "rpm"); err != nil {
		t.Fatalf("the package removal after the check: %v", err)
	}
}

func TestUninstallIsNotGatedWithoutAVerifier(t *testing.T) {
	h, _, _, _ := protectedAgent(t)
	if err := tamper.Save(h.e.store.Dir(), tamper.Policy{Enabled: true}); err != nil {
		t.Fatal(err)
	}
	if err := h.run("uninstall"); err != nil {
		t.Fatalf("uninstall: %v", err)
	}
}

func TestTamperUnlockNeedsAnAcceptedCode(t *testing.T) {
	h, _, fp, _ := protectedAgent(t)
	ctx := context.Background()
	if err := h.e.tamperUnlock(ctx); err == nil || fp.released != 0 {
		t.Fatalf("unlocked without a code: %v, released %d", err, fp.released)
	}
	if err := tamper.Authorize(h.e.store.Dir(), time.Now()); err != nil {
		t.Fatal(err)
	}
	if err := h.e.tamperUnlock(ctx); err != nil || fp.released != 1 {
		t.Fatalf("after a code: %v, released %d", err, fp.released)
	}
	if h.e.tamperManager(nil) != nil {
		t.Error("a manager for a test root")
	}
}
