//go:build drill

package host

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"io"
	"log/slog"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The watchdog's drill (scripts/drill/watchdog.sh): a Compose project of its
// own, with one service whose health check fails when the drill says so, and
// the real watchdog (real Docker, a fake clock) that has to restart it. It
// touches no container but its own: the project's name is random, and the
// watchdog looks at that project's containers in that directory only.

// drillSys is the real host side of the watchdog, except for what could harm
// the machine the drill runs on.
type drillSys struct{ *SystemWatchdog }

func (drillSys) Mounts() ([]Mount, error)            { return []Mount{{Point: "/", Options: []string{"rw"}}}, nil }
func (drillSys) WriteProbe(string) error             { return nil }
func (drillSys) ReadProbe(context.Context) error     { return nil }
func (drillSys) BootID() (string, error)             { return "drill-boot", nil }
func (drillSys) BootEvidence(context.Context) string { return "" }
func (drillSys) Reboot(context.Context) error        { panic("the drill never reboots the machine") }

const drillCompose = `name: %s
services:
  victim:
    image: busybox:1.37
    command: ["sh", "-c", "touch /flag/ok; sleep 3600"]
    tmpfs: ["/flag"]
    stop_grace_period: 1s
    healthcheck:
      test: ["CMD", "test", "-f", "/flag/ok"]
      interval: 1s
      timeout: 2s
      retries: 1
      start_period: 1s
  bystander:
    image: busybox:1.37
    command: ["sleep", "3600"]
    stop_grace_period: 1s
`

func TestDrillWatchdogRestartsAnUnhealthyService(t *testing.T) {
	if _, err := exec.LookPath("docker"); err != nil {
		t.Skip("no docker")
	}
	rnd := make([]byte, 4)
	_, _ = rand.Read(rnd)
	project := "easyrmm-wdrill-" + hex.EncodeToString(rnd)
	dir := t.TempDir()
	deploy := filepath.Join(dir, "deploy")
	data := filepath.Join(dir, "data")
	for _, d := range []string{deploy, data} {
		if err := os.MkdirAll(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	for name, body := range map[string]string{
		"docker-compose.yml": strings.Replace(drillCompose, "%s", project, 1),
		".env":               "EASYRMM_DATA_ROOT=" + data + "\n",
	} {
		if err := os.WriteFile(filepath.Join(deploy, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	d := Docker{R: ExecRunner{}}
	ctx := context.Background()
	compose := func(args ...string) string {
		t.Helper()
		out, err := d.R.Run(ctx, deploy, nil, append([]string{"compose"}, args...)...)
		if err != nil {
			t.Fatalf("docker compose %v: %v", args, err)
		}
		return string(out)
	}
	defer func() { _, _ = d.R.Run(ctx, deploy, nil, "compose", "down", "--volumes", "--timeout", "1") }()
	compose("up", "--detach", "--wait", "--wait-timeout", "120")

	now := time.Now()
	u := &Updater{Config: &Config{Deployment: deploy}, StateDir: filepath.Join(dir, "state"), Docker: d,
		Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Now: func() time.Time { return now }}
	sys := &SystemWatchdog{Docker: d, Project: project}
	w := &Watchdog{U: u, Sys: drillSys{sys}}
	state := func() string { return compose("ps", "--format", "{{.Service}} {{.Status}}") }

	// Healthy: nothing happens.
	if err := w.Run(ctx); err != nil {
		t.Fatal(err)
	}
	// Make the service unhealthy and wait for Docker to say so.
	compose("exec", "-T", "victim", "rm", "/flag/ok")
	deadline := time.Now().Add(60 * time.Second)
	for !strings.Contains(state(), "victim Up") || !strings.Contains(state(), "(unhealthy)") {
		if time.Now().After(deadline) {
			t.Fatalf("the service never turned unhealthy:\n%s", state())
		}
		time.Sleep(time.Second)
	}
	// The watchdog sees it, waits its three minutes (the clock is fake), and restarts it.
	if err := w.Run(ctx); err != nil {
		t.Fatal(err)
	}
	now = now.Add(2 * time.Minute)
	if err := w.Run(ctx); err != nil {
		t.Fatal(err)
	}
	if k := w.eventKinds(); len(k) != 0 {
		t.Fatalf("restarted too early: %v", k)
	}
	now = now.Add(2 * time.Minute)
	if err := w.Run(ctx); err != nil {
		t.Fatal(err)
	}
	if k := w.eventKinds(); len(k) != 1 || k[0] != EventServiceRestarted {
		t.Fatalf("events %v", k)
	}
	// It comes back healthy, and the other service was left alone.
	deadline = time.Now().Add(60 * time.Second)
	for strings.Contains(state(), "(unhealthy)") || strings.Contains(state(), "starting") {
		if time.Now().After(deadline) {
			t.Fatalf("still unhealthy after the restart:\n%s", state())
		}
		time.Sleep(time.Second)
	}
	if got := state(); !strings.Contains(got, "victim Up") || !strings.Contains(got, "bystander Up") {
		t.Fatalf("state:\n%s", got)
	}
	if up := compose("ps", "--format", "{{.Service}} {{.RunningFor}}", "bystander"); !strings.Contains(up, "bystander") {
		t.Fatal(up)
	}
	// The status file the server reads.
	b, err := os.ReadFile(filepath.Join(data, "updater", "status", WatchdogStatusFile))
	if err != nil || !strings.Contains(string(b), "service_restarted") {
		t.Fatalf("status: %v %s", err, b)
	}
}

func (w *Watchdog) eventKinds() []string {
	var out []string
	for _, e := range w.loadState().Events {
		out = append(out, e.Kind)
	}
	return out
}
