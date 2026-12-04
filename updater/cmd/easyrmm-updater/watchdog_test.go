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
	"time"

	"github.com/paulmataruso/easyrmm/updater/internal/host"
)

// quietSys is a host on which everything is well.
type quietSys struct{ runs int }

func (q *quietSys) Containers(context.Context, string) ([]host.Container, error) {
	q.runs++
	return []host.Container{{Service: "server", Running: true}}, nil
}
func (*quietSys) Restart(context.Context, string, string) error { return nil }
func (*quietSys) Mounts() ([]host.Mount, error) {
	return []host.Mount{{Point: "/", Options: []string{"rw"}}}, nil
}
func (*quietSys) WriteProbe(string) error             { return nil }
func (*quietSys) ReadProbe(context.Context) error     { return nil }
func (*quietSys) Uptime() (time.Duration, error)      { return time.Hour, nil }
func (*quietSys) BootID() (string, error)             { return "boot", nil }
func (*quietSys) MarkRebooting() (bool, error)        { return true, nil }
func (*quietSys) Reboot(context.Context) error        { panic("the test host never reboots") }
func (*quietSys) BootEvidence(context.Context) string { return "" }
func (*quietSys) Integrity(context.Context, string) (host.IntegrityResult, error) {
	return host.IntegrityResult{}, nil
}

// The watchdog command is what easyrmm-watchdog.timer runs.
func TestWatchdogCommand(t *testing.T) {
	defer host.OwnerForTests(uint32(os.Geteuid()))()
	dir := t.TempDir()
	deploy := filepath.Join(dir, "deploy")
	data := filepath.Join(dir, "data")
	for _, d := range []string{deploy, data} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for name, body := range map[string]string{"docker-compose.yml": "name: easyrmm\n", ".env": "EASYRMM_DATA_ROOT=" + data + "\n"} {
		if err := os.WriteFile(filepath.Join(deploy, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	u := newUpdater(&host.Config{Deployment: deploy, Channel: "stable"}, slog.New(slog.NewTextHandler(io.Discard, nil)))
	u.StateDir = filepath.Join(dir, "state")
	var stdout, stderr bytes.Buffer
	sys := &quietSys{}
	e := env{stdin: strings.NewReader(""), stdout: &stdout, stderr: &stderr, watchdogSys: sys}
	c, err := parseCommand("watchdog", nil, &stderr)
	if err != nil {
		t.Fatal(err)
	}
	if code := c.run(context.Background(), u, e, u.Log); code != 0 {
		t.Fatalf("exit %d: %s", code, stderr.String())
	}
	if sys.runs == 0 {
		t.Error("the watchdog did not look at the containers")
	}
	if _, err := os.Stat(filepath.Join(data, "updater", "status", host.WatchdogStatusFile)); err != nil {
		t.Errorf("no status: %v", err)
	}
	if _, err := parseCommand("watchdog", []string{"extra"}, &stderr); err == nil {
		t.Error("watchdog takes no arguments")
	}
}
