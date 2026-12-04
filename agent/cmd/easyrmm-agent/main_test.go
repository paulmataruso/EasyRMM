package main

import (
	"bytes"
	"context"
	"encoding/json"
	"encoding/pem"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"reflect"
	"runtime"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/host"
	"github.com/paulmataruso/easyrmm/agent/state"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// fakeServer enrolls with token ert_good and accepts heartbeats.
func fakeServer(t *testing.T, beats *atomic.Int32) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch r.URL.Path {
		case agentproto.PathEnroll:
			var in agentproto.EnrollRequest
			_ = json.NewDecoder(r.Body).Decode(&in)
			if in.Token != "ert_good" {
				w.WriteHeader(http.StatusUnauthorized)
				_, _ = io.WriteString(w, `{"error":{"code":"token_invalid","message":"no"}}`)
				return
			}
			_, _ = io.WriteString(w, `{"deviceId":"dev-42","heartbeatSeconds":60}`)
		case agentproto.PathHeartbeat:
			beats.Add(1)
			_, _ = io.WriteString(w, `{"heartbeatSeconds":60,"meshAgent":{"available":false}}`)
		}
	}))
	t.Cleanup(srv.Close)
	return srv
}

type harness struct {
	e     *env
	out   *bytes.Buffer
	calls []string
}

func newHarness(t *testing.T) *harness {
	t.Helper()
	root := t.TempDir()
	h := &harness{out: &bytes.Buffer{}}
	p := host.Paths{Root: root, OS: "linux"}
	h.e = &env{
		paths: p, stdout: h.out,
		log: slog.New(slog.NewTextHandler(io.Discard, nil)),
		sd: host.Systemd{Dir: p.Units(), Run: func(_ context.Context, name string, args ...string) ([]byte, error) {
			h.calls = append(h.calls, name+" "+strings.Join(args, " "))
			return []byte("active\n"), nil
		}},
		command: func(_ context.Context, name string, args ...string) ([]byte, error) {
			h.calls = append(h.calls, name+" "+strings.Join(args, " "))
			return nil, nil
		},
		isRoot: func() bool { return true }, hasServices: func() bool { return true },
	}
	return h
}

// run runs a command as a new process would: with the state folder not
// checked yet.
func (h *harness) run(args ...string) error {
	h.out.Reset()
	h.e.store = state.Store{}
	return h.e.dispatch(context.Background(), args, io.Discard)
}

func TestCommands(t *testing.T) {
	var out bytes.Buffer
	if err := run(context.Background(), []string{"version"}, &out, io.Discard); err != nil || !strings.HasPrefix(out.String(), "easyrmm-agent dev (") {
		t.Errorf("version: %q, %v", out.String(), err)
	}
	out.Reset()
	if err := run(context.Background(), []string{"help"}, &out, io.Discard); err != nil || !strings.Contains(out.String(), "usage: easyrmm-agent") {
		t.Errorf("help: %v", err)
	}
	if err := run(context.Background(), nil, io.Discard, io.Discard); err == nil {
		t.Error("no command accepted")
	}
	if err := run(context.Background(), []string{"dance"}, io.Discard, io.Discard); err == nil {
		t.Error("unknown command accepted")
	}
}

func TestEnrollRunStatusUninstall(t *testing.T) {
	linuxOnly(t)
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)

	if err := h.run("status"); err != nil || !strings.Contains(h.out.String(), "Not enrolled.") {
		t.Errorf("status before enrolling: %q, %v", h.out, err)
	}
	if err := h.run("enroll"); err == nil || !strings.Contains(err.Error(), "--server is required") {
		t.Errorf("enroll without a server: %v", err)
	}
	if err := h.run("enroll", "--server", "http://rmm.example.com"); err == nil {
		t.Error("plain HTTP to a remote server accepted")
	}
	t.Setenv("EASYRMM_TOKEN", "")
	if err := h.run("enroll", "--server", srv.URL); err == nil || !strings.Contains(err.Error(), "deployment token is required") {
		t.Errorf("enroll without a token: %v", err)
	}
	if err := h.run("enroll", "--server", srv.URL, "--token", "ert_bad"); err == nil || !strings.Contains(err.Error(), "token_invalid") {
		t.Errorf("enroll with a bad token: %v", err)
	}
	if err := h.run("enroll", "--server", srv.URL, "--ca-file", filepath.Join(t.TempDir(), "none.pem"), "--token", "ert_good"); err == nil {
		t.Error("missing CA file accepted")
	}
	if err := h.run("enroll", "--bogus"); err == nil {
		t.Error("unknown flag accepted")
	}

	// The token from the environment, as the installer passes it.
	t.Setenv("EASYRMM_TOKEN", "ert_good")
	if err := h.run("enroll", "--server", srv.URL+"/"); err != nil || !strings.Contains(h.out.String(), "as device dev-42") {
		t.Fatalf("enroll: %q, %v", h.out, err)
	}
	cfg, _, err := h.e.store.Load()
	if err != nil || cfg.MeshAgentMode != "child" || cfg.Server != srv.URL {
		t.Fatalf("saved enrollment = %+v, %v", cfg, err)
	}
	if err := h.run("enroll", "--server", srv.URL); err != nil || !strings.Contains(h.out.String(), "Already enrolled") {
		t.Errorf("enrolling again: %q, %v", h.out, err)
	}
	if err := h.run("enroll", "--server", "https://other.example.com"); err == nil || !strings.Contains(err.Error(), "uninstall") {
		t.Errorf("enrolling with another server: %v", err)
	}

	// run sends a heartbeat and stops with its context.
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	go func() { done <- h.e.dispatch(ctx, []string{"run"}, io.Discard) }()
	// Wait for the agent to record the heartbeat and the MeshAgent answer,
	// not just for the server to see the heartbeat: on a busy machine the
	// agent could otherwise stop before saving its status.
	deadline := time.Now().Add(10 * time.Second)
	for time.Now().Before(deadline) {
		st, err := h.e.store.LoadStatus()
		if beats.Load() > 0 && err == nil && !st.LastHeartbeat.IsZero() && st.MeshAgent != "" {
			break
		}
		time.Sleep(20 * time.Millisecond)
	}
	cancel()
	if err := <-done; err != nil || beats.Load() == 0 {
		t.Fatalf("run: %v, %d heartbeats", err, beats.Load())
	}

	if err := h.run("status"); err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"Server:     " + srv.URL, "Device:     dev-42", "Service:    active", "Heartbeat:  ", "MeshAgent:  not available from the server"} {
		if !strings.Contains(h.out.String(), want) {
			t.Errorf("status lacks %q:\n%s", want, h.out)
		}
	}

	if err := h.run("uninstall"); err != nil || !strings.Contains(h.out.String(), "removed") {
		t.Fatalf("uninstall: %q, %v", h.out, err)
	}
	if _, err := os.Stat(h.e.paths.State()); !os.IsNotExist(err) {
		t.Error("state kept after uninstall")
	}
	if err := h.run("uninstall"); err != nil {
		t.Errorf("uninstalling twice: %v", err)
	}
}

func TestInstallAsService(t *testing.T) {
	linuxOnly(t)
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)

	h.e.isRoot = func() bool { return false }
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err == nil || !strings.Contains(err.Error(), "as root") {
		t.Errorf("install without root: %v", err)
	}
	h.e.isRoot, h.e.hasServices = func() bool { return true }, func() bool { return false }
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err == nil || !strings.Contains(err.Error(), "systemd is not running") {
		t.Errorf("install without systemd: %v", err)
	}
	h.e.hasServices = func() bool { return true }

	// A private CA is copied into the agent's state.
	ca := filepath.Join(t.TempDir(), "ca.pem")
	if err := os.WriteFile(ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte("x")}), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good", "--ca-file", ca); err == nil {
		t.Error("a CA file without a valid certificate was accepted")
	}
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err != nil {
		t.Fatalf("install: %v", err)
	}
	cfg, _, _ := h.e.store.Load()
	if cfg.MeshAgentMode != "service" {
		t.Errorf("mode = %s", cfg.MeshAgentMode)
	}
	unit, err := os.ReadFile(filepath.Join(h.e.paths.Units(), host.AgentUnit))
	if err != nil || !strings.Contains(string(unit), "ExecStart="+h.e.paths.Binary()+" run") {
		t.Errorf("unit = %q, %v", unit, err)
	}
	if st, err := os.Stat(h.e.paths.Binary()); err != nil || st.Mode().Perm() != 0o755 {
		t.Errorf("installed binary: %v", err)
	}
	if !strings.Contains(strings.Join(h.calls, ";"), "systemctl enable --now easyrmm-agent.service") {
		t.Errorf("systemctl calls = %v", h.calls)
	}
	if !strings.Contains(h.out.String(), "running as easyrmm-agent.service") {
		t.Errorf("output = %q", h.out)
	}
	// Installing again keeps the enrollment and refreshes the service; the
	// same build needs no restart.
	h.calls = nil
	if err := h.run("install", "--server", srv.URL); err != nil || !strings.Contains(h.out.String(), "Already enrolled") {
		t.Errorf("reinstall: %q, %v", h.out, err)
	}
	if strings.Contains(strings.Join(h.calls, ";"), "restart") {
		t.Errorf("same build restarted: %v", h.calls)
	}
	// A new build replaces the installed one and restarts the service.
	if err := os.WriteFile(h.e.paths.Binary(), []byte("older build"), 0o755); err != nil {
		t.Fatal(err)
	}
	h.calls = nil
	if err := h.run("install", "--server", srv.URL); err != nil || !strings.Contains(strings.Join(h.calls, ";"), "systemctl restart easyrmm-agent.service") {
		t.Errorf("upgrade: %v, calls %v", err, h.calls)
	}
	// A new enrollment over a running agent restarts it even for the same
	// build: the old process holds the old identity and must not check in
	// again.
	for _, f := range []string{"agent.json", "device.key"} {
		_ = os.Remove(filepath.Join(h.e.store.Dir(), f))
	}
	h.calls = nil
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err != nil || !strings.Contains(strings.Join(h.calls, ";"), "systemctl restart easyrmm-agent.service") {
		t.Errorf("enrolled again: %v, calls %v", err, h.calls)
	}
}

// linuxOnly skips a test of the Linux layout (systemd, MeshAgent as a
// child process) on Windows; TestWindowsLayout covers Windows.
func linuxOnly(t *testing.T) {
	t.Helper()
	if runtime.GOOS == "windows" {
		t.Skip("tests the Linux layout")
	}
}

// services records what a Windows service manager is asked to do.
type services struct {
	installed []host.Service
	removed   []string
	// kept are the services a start watchdog was registered for, and
	// keepErr what registering answers.
	kept    []host.Service
	keepErr error
}

func (s *services) KeepStarted(_ context.Context, svc host.Service) error {
	s.kept = append(s.kept, svc)
	return s.keepErr
}

func (s *services) Install(_ context.Context, svc host.Service) error {
	s.installed = append(s.installed, svc)
	return nil
}
func (s *services) Restart(context.Context, string) error { return nil }
func (s *services) Stop(context.Context, string) error    { return nil }
func (s *services) Remove(_ context.Context, name string) error {
	s.removed = append(s.removed, name)
	return nil
}
func (s *services) State(context.Context, string) string { return "running" }

// The agent runs without its start watchdog: an install goes through where
// the task cannot be registered, and the log says so.
func TestInstallWithoutTheStartWatchdog(t *testing.T) {
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)
	var logged bytes.Buffer
	h.e.log = slog.New(slog.NewTextHandler(&logged, nil))
	svcs := &services{keepErr: errors.New("the Task Scheduler service is not available")}
	h.e.paths.OS, h.e.sd = "windows", svcs
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err != nil {
		t.Fatalf("install: %v", err)
	}
	if len(svcs.installed) != 1 || len(svcs.kept) != 1 {
		t.Errorf("installed %d services, tried the watchdog %d times", len(svcs.installed), len(svcs.kept))
	}
	if !strings.Contains(logged.String(), "could not be registered") || !strings.Contains(logged.String(), "Task Scheduler service is not available") {
		t.Errorf("the log does not say the task is missing: %s", logged.String())
	}
}

// TestWindowsLayout installs, inspects and removes an agent laid out as on
// Windows, with a stand-in for the service manager.
func TestWindowsLayout(t *testing.T) {
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)
	svcs := &services{}
	h.e.paths.OS, h.e.sd = "windows", svcs

	h.e.isRoot = func() bool { return false }
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err == nil || !strings.Contains(err.Error(), "started as administrator") {
		t.Errorf("install without elevation: %v", err)
	}
	h.e.isRoot = func() bool { return true }
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(h.e.paths.Binary(), filepath.Join("Program Files", "EasyRMM", "Agent", "easyrmm-agent.exe")) {
		t.Errorf("binary = %s", h.e.paths.Binary())
	}
	if _, err := os.Stat(h.e.paths.Binary()); err != nil {
		t.Errorf("binary not installed: %v", err)
	}
	if len(svcs.installed) != 1 || svcs.installed[0].Name != host.AgentWindowsService || !strings.Contains(h.out.String(), "running as the EasyRMMAgent service") {
		t.Errorf("installed %+v, output %q", svcs.installed, h.out)
	}
	// What starts the service again when a start of it timed out is
	// registered with it (ADR-0084).
	if len(svcs.kept) != 1 || svcs.kept[0].Name != host.AgentWindowsService || svcs.kept[0].Binary != h.e.paths.Binary() {
		t.Errorf("start watchdog registered for %+v", svcs.kept)
	}
	if err := h.run("status"); err != nil || !strings.Contains(h.out.String(), "Service:    running") ||
		!strings.Contains(h.out.String(), "Log:        "+filepath.Join(h.e.paths.State(), "logs", "agent.log")) {
		t.Errorf("status: %q, %v", h.out, err)
	}
	// Only administrators may open the state folder on Windows.
	h.e.isRoot = func() bool { return false }
	if err := h.run("status"); err == nil || !strings.Contains(err.Error(), "started as administrator") {
		t.Errorf("status without elevation: %v", err)
	}
	h.e.isRoot = func() bool { return true }
	if err := h.run("uninstall"); err != nil || !strings.Contains(h.out.String(), "removed") {
		t.Fatalf("uninstall: %q, %v", h.out, err)
	}
	if len(svcs.removed) == 0 || svcs.removed[0] != host.AgentWindowsService {
		t.Errorf("removed services = %v", svcs.removed)
	}
	if _, err := os.Stat(filepath.Dir(filepath.Dir(h.e.paths.Binary()))); !os.IsNotExist(err) {
		t.Errorf("program folder kept: %v", err)
	}
}

func TestLogFile(t *testing.T) {
	path := filepath.Join(t.TempDir(), "logs", logName)
	l, err := openLog(path, 64)
	if err != nil {
		t.Fatal(err)
	}
	for range 3 {
		if _, err := l.Write([]byte(strings.Repeat("x", 30) + "\n")); err != nil {
			t.Fatal(err)
		}
	}
	if err := l.Close(); err != nil {
		t.Fatal(err)
	}
	if _, err := l.Write([]byte("closed")); err == nil {
		t.Error("write after close")
	}
	cur, _ := os.ReadFile(path)
	old, _ := os.ReadFile(path + ".1")
	if len(cur) != 31 || len(old) != 62 {
		t.Errorf("current %d bytes, previous %d", len(cur), len(old))
	}
	if l.Close() != nil {
		t.Error("closing twice")
	}
}

func TestRunWithoutEnrollment(t *testing.T) {
	h := newHarness(t)
	if runtime.GOOS == "windows" {
		h.e.paths.OS = "windows" // the state is checked below ProgramData
	}
	if err := h.run("run"); !errors.Is(err, state.ErrNotEnrolled) {
		t.Errorf("run without an enrollment: %v", err)
	}
}

// TestServiceLog: the Windows service opens its log only once the state
// folder is checked, in that folder.
func TestServiceLog(t *testing.T) {
	h := newHarness(t)
	h.e.paths.OS = "windows"
	lf, err := h.e.openServiceLog()
	if err != nil {
		t.Fatal(err)
	}
	if h.e.store.Dir() != h.e.paths.State() {
		t.Errorf("store = %q", h.e.store.Dir())
	}
	h.e.log.Info("hello")
	if err := lf.Close(); err != nil {
		t.Fatal(err)
	}
	if b, err := os.ReadFile(filepath.Join(h.e.paths.Logs(), logName)); err != nil || !strings.Contains(string(b), "hello") {
		t.Errorf("log = %q, %v", b, err)
	}

	// Without a log, the service logs nowhere rather than into memory. (On
	// Windows the check moves aside a folder made this way, with the access
	// list it inherits: TestServiceLogNotThroughJunction.)
	if runtime.GOOS == "windows" {
		return
	}
	h = newHarness(t)
	h.e.paths.OS = "windows"
	if err := os.MkdirAll(h.e.paths.State(), 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(h.e.paths.Logs(), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if _, err := h.e.openServiceLog(); err == nil {
		t.Error("a log under a file opened")
	}
	h.e.log.Info("dropped")
}

// TestRunEmptiesWorkOnWindows: an agent laid out as on Windows starts with
// the scripts' working folders empty, since the state check leaves them
// out, and keeps the journal.
func TestRunEmptiesWorkOnWindows(t *testing.T) {
	linuxOnly(t) // runs the whole agent; Windows' own test is TestLeftoversInWork
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)
	h.e.paths.OS = "windows"
	if err := h.run("enroll", "--server", srv.URL, "--token", "ert_good"); err != nil {
		t.Fatal(err)
	}
	jobs := filepath.Join(h.e.paths.State(), "jobs")
	for _, d := range []string{filepath.Join(jobs, "work", "run-x"), filepath.Join(jobs, "journal")} {
		if err := os.MkdirAll(d, 0o700); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(jobs, "work", "run-x", "left"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan error, 1)
	h.e.store = state.Store{}
	go func() { done <- h.e.dispatch(ctx, []string{"run"}, io.Discard) }()
	deadline := time.Now().Add(10 * time.Second)
	for beats.Load() == 0 && time.Now().Before(deadline) {
		time.Sleep(20 * time.Millisecond)
	}
	cancel()
	if err := <-done; err != nil || beats.Load() == 0 {
		t.Fatalf("run: %v, %d heartbeats", err, beats.Load())
	}
	if _, err := os.Stat(filepath.Join(jobs, "work")); !os.IsNotExist(err) {
		t.Errorf("the scripts' working folder was kept: %v", err)
	}
	if _, err := os.Stat(filepath.Join(jobs, "journal")); err != nil {
		t.Errorf("the journal went: %v", err)
	}
}

// TestRepairInstall: repair-install puts an enrolled agent back in place:
// its program in the program directory, its service registered as the
// installer registers it, and started. It keeps the enrollment, makes none,
// and refuses a machine that is not enrolled or a caller without rights.
func TestRepairInstall(t *testing.T) {
	linuxOnly(t)
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)

	// Not enrolled: nothing is installed.
	if err := h.run("repair-install"); err == nil || !strings.Contains(err.Error(), "not enrolled") {
		t.Fatalf("repair-install of a machine that is not enrolled: %v", err)
	}
	if _, err := os.Stat(h.e.paths.Binary()); err == nil {
		t.Error("repair-install put a program on a machine that is not enrolled")
	}
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err != nil {
		t.Fatalf("install: %v", err)
	}
	cfg, key, err := h.e.store.Load()
	if err != nil {
		t.Fatal(err)
	}

	h.e.isRoot = func() bool { return false }
	if err := h.run("repair-install"); err == nil || !strings.Contains(err.Error(), "as root") {
		t.Errorf("without root: %v", err)
	}
	h.e.isRoot, h.e.hasServices = func() bool { return true }, func() bool { return false }
	if err := h.run("repair-install"); err == nil || !strings.Contains(err.Error(), "systemd is not running") {
		t.Errorf("without systemd: %v", err)
	}
	h.e.hasServices = func() bool { return true }

	// The program and the unit are gone.
	if err := os.Remove(h.e.paths.Binary()); err != nil {
		t.Fatal(err)
	}
	if err := os.Remove(filepath.Join(h.e.paths.Units(), host.AgentUnit)); err != nil {
		t.Fatal(err)
	}
	h.calls = nil
	if err := h.run("repair-install"); err != nil {
		t.Fatalf("repair-install: %v", err)
	}
	if st, err := os.Stat(h.e.paths.Binary()); err != nil || st.Mode().Perm() != 0o755 {
		t.Errorf("the program is not back: %v", err)
	}
	unit, err := os.ReadFile(filepath.Join(h.e.paths.Units(), host.AgentUnit))
	if err != nil || !strings.Contains(string(unit), "ExecStart="+h.e.paths.Binary()+" run") {
		t.Errorf("unit = %q, %v", unit, err)
	}
	if !strings.Contains(strings.Join(h.calls, ";"), "systemctl enable --now easyrmm-agent.service") {
		t.Errorf("the service was not registered and started: %v", h.calls)
	}
	if !strings.Contains(h.out.String(), "as device "+cfg.DeviceID) {
		t.Errorf("output = %q", h.out)
	}
	after, key2, err := h.e.store.Load()
	if err != nil || !reflect.DeepEqual(*after, *cfg) || !key2.Equal(key) {
		t.Errorf("the enrollment changed: %v", err)
	}
	if beats.Load() != 0 {
		t.Error("repair-install talked to the server")
	}
}

// TestRecoveryCopyGoesFirst: removing the agent deletes the recovery copy
// before anything else.
func TestRecoveryCopyGoesFirst(t *testing.T) {
	linuxOnly(t)
	var beats atomic.Int32
	srv := fakeServer(t, &beats)
	h := newHarness(t)
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err != nil {
		t.Fatal(err)
	}
	exe := filepath.Join(t.TempDir(), "easyrmm-agent")
	if err := os.WriteFile(exe, []byte("this build"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := h.e.store.KeepRecovery(exe); err != nil {
		t.Fatal(err)
	}
	copyPath := h.e.store.RecoveryCopy(exe)
	if b, err := os.ReadFile(copyPath); err != nil || string(b) != "this build" {
		t.Fatalf("recovery copy: %q, %v", b, err)
	}
	// The first thing the uninstall runs is a systemctl call; by then the
	// copy is gone.
	var seen bool
	h.e.sd = host.Systemd{Dir: h.e.paths.Units(), Run: func(_ context.Context, name string, args ...string) ([]byte, error) {
		if !seen {
			seen = true
			if _, err := os.Stat(copyPath); err == nil {
				t.Error("the recovery copy was still there when the service was removed")
			}
		}
		return []byte("active\n"), nil
	}}
	if err := h.run("uninstall"); err != nil {
		t.Fatal(err)
	}
	if !seen {
		t.Error("the uninstall never reached the service manager")
	}
}

// A failed install leaves no service, process or file it made: not the copy
// of a CA from a failed enrollment, and, when starting the service fails
// after enrolling, not the unit, the program or the enrollment either.
func TestFailedInstallLeavesNothing(t *testing.T) {
	linuxOnly(t)
	srv := fakeServer(t, new(atomic.Int32))
	h := newHarness(t)
	ca := filepath.Join(t.TempDir(), "ca.pem")
	if err := os.WriteFile(ca, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: []byte("x")}), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good", "--ca-file", ca); err == nil {
		t.Fatal("a CA file without a valid certificate was accepted")
	}
	if _, err := os.Stat(filepath.Join(h.e.paths.State(), "ca.pem")); err == nil {
		t.Error("the failed enrollment kept its copy of the CA")
	}

	// Starting the service fails after the enrollment.
	p := h.e.paths
	h.e.sd = host.Systemd{Dir: p.Units(), Run: func(_ context.Context, name string, args ...string) ([]byte, error) {
		if len(args) > 0 && args[0] == "enable" {
			return []byte("boom"), errors.New("exit status 1")
		}
		return nil, nil
	}}
	if err := h.run("install", "--server", srv.URL, "--token", "ert_good"); err == nil {
		t.Fatal("install succeeded although the service did not start")
	}
	for _, f := range []string{filepath.Join(p.Units(), host.AgentUnit), p.Binary()} {
		if _, err := os.Stat(f); err == nil {
			t.Errorf("%s was left behind by a failed install", f)
		}
	}
	if _, _, err := h.e.store.Load(); !errors.Is(err, state.ErrNotEnrolled) {
		t.Errorf("the failed install kept its enrollment: %v", err)
	}
}
