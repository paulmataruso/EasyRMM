package main

import (
	"bytes"
	"context"
	"io"
	"log/slog"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/updater/internal/host"
)

// The requests command is what easyrmm-updater-requests.path runs.
func TestRequestsCommand(t *testing.T) {
	dir := t.TempDir()
	deploy := filepath.Join(dir, "deploy")
	data := filepath.Join(dir, "data")
	u := newUpdater(&host.Config{Deployment: deploy, Channel: "stable"}, slog.New(slog.NewTextHandler(io.Discard, nil)))
	u.StateDir = filepath.Join(dir, "state")
	var stdout, stderr bytes.Buffer
	e := env{stdin: strings.NewReader(""), stdout: &stdout, stderr: &stderr}
	c := &command{name: "requests"}
	if code := c.run(context.Background(), u, e, u.Log); code != 1 {
		t.Errorf("without a deployment: exit %d", code)
	}
	if os.Geteuid() != 0 {
		t.Skip("the updater reads the deployment's files only when root owns them; run as root to check the rest")
	}
	if err := os.MkdirAll(deploy, 0o755); err != nil {
		t.Fatal(err)
	}
	for name, body := range map[string]string{"docker-compose.yml": "name: easyrmm\n", ".env": "EASYRMM_DATA_ROOT=" + data + "\n"} {
		if err := os.WriteFile(filepath.Join(deploy, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	// No requests directory: nothing to do.
	if code := c.run(context.Background(), u, e, u.Log); code != 0 {
		t.Errorf("with nothing asked: exit %d", code)
	}
}
