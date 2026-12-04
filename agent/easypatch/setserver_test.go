//go:build !windows

package easypatch

import (
	"context"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

func TestSetServerRunsTheAgentsCommand(t *testing.T) {
	dir := t.TempDir()
	bin := filepath.Join(dir, "easypatch-agent")
	out := filepath.Join(dir, "args")
	script := func(body string) {
		t.Helper()
		if err := os.WriteFile(bin, []byte("#!/bin/sh\n"+body+"\n"), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	old := Binary
	t.Cleanup(func() { Binary = old })
	Binary = func() string { return bin }

	script(`echo "$@" > ` + out)
	if err := SetServer(context.Background(), "https://rmm.example.com"); err != nil {
		t.Fatal(err)
	}
	if b, _ := os.ReadFile(out); strings.TrimSpace(string(b)) != "set-server https://rmm.example.com" {
		t.Errorf("ran with %q", b)
	}

	script(`echo "error: the engine at https://rmm.example.com did not accept this agent"; exit 6`)
	if err := SetServer(context.Background(), "https://rmm.example.com"); err == nil ||
		!strings.Contains(err.Error(), "exit code 6") || !strings.Contains(err.Error(), "did not accept") {
		t.Errorf("a failed command: %v", err)
	}

	// An agent from before set-server answers with a usage error.
	script(`echo "error: Unknown command 'set-server'."; exit 2`)
	if err := SetServer(context.Background(), "https://rmm.example.com"); err == nil || !strings.Contains(err.Error(), "too old") {
		t.Errorf("an old agent: %v", err)
	}

	Binary = func() string { return filepath.Join(dir, "missing") }
	if err := SetServer(context.Background(), "https://rmm.example.com"); err == nil {
		t.Error("no agent installed")
	}
	Binary = func() string { return "" }
	if err := SetServer(context.Background(), "https://rmm.example.com"); err == nil {
		t.Error("no agent on this kind of device")
	}
}
