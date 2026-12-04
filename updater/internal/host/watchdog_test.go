package host

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"

	"log/slog"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"syscall"
	"testing"
	"time"
)

// fakeSys is the host as a test sets it up.
type fakeSys struct {
	containers  []Container
	listErr     error
	restartErr  error
	restarted   []string
	mounts      []Mount
	writeErr    error
	readErr     error
	uptime      time.Duration
	boot        string
	marked      bool
	rebooted    int
	rebootErr   error
	evidence    string
	integrity   IntegrityResult
	integrityEr error
	checks      int
}

func (f *fakeSys) Containers(context.Context, string) ([]Container, error) {
	return f.containers, f.listErr
}
func (f *fakeSys) Restart(_ context.Context, _, svc string) error {
	f.restarted = append(f.restarted, svc)
	return f.restartErr
}
func (f *fakeSys) Mounts() ([]Mount, error)        { return f.mounts, nil }
func (f *fakeSys) WriteProbe(string) error         { return f.writeErr }
func (f *fakeSys) ReadProbe(context.Context) error { return f.readErr }
func (f *fakeSys) Uptime() (time.Duration, error)  { return f.uptime, nil }
func (f *fakeSys) BootID() (string, error)         { return f.boot, nil }
func (f *fakeSys) MarkRebooting() (bool, error) {
	if f.marked {
		return false, nil
	}
	f.marked = true
	return true, nil
}
func (f *fakeSys) Reboot(context.Context) error        { f.rebooted++; return f.rebootErr }
func (f *fakeSys) BootEvidence(context.Context) string { return f.evidence }
func (f *fakeSys) Integrity(context.Context, string) (IntegrityResult, error) {
	f.checks++
	return f.integrity, f.integrityEr
}

type wdHarness struct {
	t    *testing.T
	w    *Watchdog
	sys  *fakeSys
	now  time.Time
	dir  string
	data string
}

func newWD(t *testing.T) *wdHarness {
	t.Helper()
	dir := t.TempDir()
	deploy := filepath.Join(dir, "deploy")
	data := filepath.Join(dir, "data")
	if err := os.MkdirAll(deploy, 0o755); err != nil || os.MkdirAll(data, 0o755) != nil {
		t.Fatal(err)
	}
	for name, body := range map[string]string{"docker-compose.yml": "name: easyrmm\n", ".env": "EASYRMM_DATA_ROOT=" + data + "\n"} {
		if err := os.WriteFile(filepath.Join(deploy, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	h := &wdHarness{t: t, sys: &fakeSys{boot: "boot-1", uptime: 48 * time.Hour, mounts: []Mount{{Point: "/", Options: []string{"rw", "relatime"}}}}, now: time.Date(2026, 12, 4, 10, 0, 0, 0, time.UTC), dir: dir, data: data}
	u := &Updater{Config: &Config{Deployment: deploy}, StateDir: filepath.Join(dir, "state"), Log: slog.New(slog.NewTextHandler(io.Discard, nil)), Now: func() time.Time { return h.now }}
	h.w = &Watchdog{U: u, Sys: h.sys}
	return h
}

// run is one run, one minute after the last.
func (h *wdHarness) run() {
	h.t.Helper()
	if err := h.w.Run(context.Background()); err != nil {
		h.t.Fatal(err)
	}
}

func (h *wdHarness) tick(d time.Duration) { h.now = h.now.Add(d) }

func (h *wdHarness) status() WatchdogStatus {
	h.t.Helper()
	b, err := os.ReadFile(filepath.Join(h.data, "updater", "status", WatchdogStatusFile))
	if err != nil {
		h.t.Fatal(err)
	}
	var s WatchdogStatus
	if err := json.Unmarshal(b, &s); err != nil {
		h.t.Fatal(err)
	}
	return s
}

func (h *wdHarness) kinds() []string {
	var out []string
	for _, e := range h.status().Events {
		out = append(out, e.Kind)
	}
	return out
}

func (h *wdHarness) setConfig(c WatchdogConfig) {
	h.t.Helper()
	b, _ := json.Marshal(c)
	if err := os.MkdirAll(h.w.U.StateDir, 0o700); err != nil {
		h.t.Fatal(err)
	}
	if err := os.WriteFile(h.w.U.watchdogConfigPath(), b, 0o600); err != nil {
		h.t.Fatal(err)
	}
}

func unhealthy(svc string) Container { return Container{Service: svc, Running: true, Unhealthy: true} }
func healthy(svc string) Container   { return Container{Service: svc, Running: true} }

func TestWatchdogRestartsAServiceUnhealthyForThreeMinutes(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{healthy("postgres"), unhealthy("server")}
	h.run() // first seen
	h.tick(time.Minute)
	h.run()
	h.tick(time.Minute)
	h.run()
	if len(h.sys.restarted) != 0 {
		t.Fatalf("restarted after 2 minutes: %v", h.sys.restarted)
	}
	h.tick(time.Minute)
	h.run() // 3 minutes
	if strings.Join(h.sys.restarted, ",") != "server" {
		t.Fatalf("restarted: %v", h.sys.restarted)
	}
	if k := h.kinds(); len(k) != 1 || k[0] != EventServiceRestarted {
		t.Errorf("events %v", k)
	}
	if !h.status().Events[0].Recovery {
		t.Error("a restart is a recovery the console tells")
	}
}

func TestWatchdogBacksOffAndGivesUp(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{unhealthy("meshcentral")}
	var restartedAt []int
	for minute := 0; minute < 120; minute++ {
		before := len(h.sys.restarted)
		h.run()
		if len(h.sys.restarted) > before {
			restartedAt = append(restartedAt, minute)
		}
		h.tick(time.Minute)
	}
	// 3 minutes unhealthy, then 5 and 10 minutes of backoff; then it stops.
	want := []int{3, 8, 18}
	if fmt.Sprint(restartedAt) != fmt.Sprint(want) {
		t.Fatalf("restarts at minutes %v, want %v", restartedAt, want)
	}
	gaveUp := 0
	for _, k := range h.kinds() {
		if k == EventServiceGaveUp {
			gaveUp++
		}
	}
	if gaveUp != 1 {
		t.Errorf("gave up told %d times: %v", gaveUp, h.kinds())
	}
	// Healthy again: forgotten, so a later failure starts over.
	h.sys.containers = []Container{healthy("meshcentral")}
	h.run()
	h.sys.containers = []Container{unhealthy("meshcentral")}
	n := len(h.sys.restarted)
	for i := 0; i < 4; i++ {
		h.tick(time.Minute)
		h.run()
	}
	if len(h.sys.restarted) != n+1 {
		t.Errorf("after recovering, the next failure is restarted again: %v", h.sys.restarted)
	}
}

func TestWatchdogRestartOffAndRestartFailure(t *testing.T) {
	h := newWD(t)
	h.setConfig(WatchdogConfig{Restart: false, Reboot: true, Check: true})
	h.sys.containers = []Container{unhealthy("server")}
	for i := 0; i < 6; i++ {
		h.run()
		h.tick(time.Minute)
	}
	if len(h.sys.restarted) != 0 {
		t.Errorf("restarted with restart off: %v", h.sys.restarted)
	}
	h.setConfig(WatchdogConfig{Restart: true, Reboot: true, Check: true})
	h.sys.restartErr = errors.New("docker: no such service")
	h.run()
	if k := h.kinds(); len(k) != 1 || k[0] != EventRestartFailed {
		t.Errorf("events %v", k)
	}
	if got := h.status().Config; !got.Restart || !got.Reboot {
		t.Errorf("the status shows the settings in force: %+v", got)
	}
}

func TestWatchdogOrdersDatabaseFirst(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{unhealthy("server"), unhealthy("postgres"), unhealthy("keystore")}
	for i := 0; i < 4; i++ {
		h.run()
		h.tick(time.Minute)
	}
	if got := strings.Join(h.sys.restarted, ","); got != "postgres,keystore,server" {
		t.Errorf("order %s", got)
	}
}

func TestWatchdogWaitsForTheLockAndTheHold(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{unhealthy("server")}
	unlock, err := h.w.U.lock()
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 5; i++ {
		h.run()
		h.tick(time.Minute)
	}
	unlock()
	if len(h.sys.restarted) != 0 {
		t.Errorf("restarted while the updater's lock was held: %v", h.sys.restarted)
	}
	// The server held for an upgrade is not restarted either.
	if err := statusDirOf(h.data).Hold(); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 5; i++ {
		h.run()
		h.tick(time.Minute)
	}
	if len(h.sys.restarted) != 0 {
		t.Errorf("restarted while held: %v", h.sys.restarted)
	}
	if err := statusDirOf(h.data).Unhold(); err != nil {
		t.Fatal(err)
	}
	// The clock of an unhealthy service starts when the watchdog can look.
	for i := 0; i < 4; i++ {
		h.run()
		h.tick(time.Minute)
	}
	if len(h.sys.restarted) != 1 {
		t.Errorf("restarted %v once the hold ended", h.sys.restarted)
	}
}

func (h *wdHarness) readOnly() {
	h.sys.mounts = []Mount{{Point: "/", Options: []string{"ro", "relatime"}}}
}

func TestWatchdogRebootsAReadOnlyHostOnceTheDiskReads(t *testing.T) {
	h := newWD(t)
	h.run()
	h.readOnly()
	h.sys.readErr = errors.New("input/output error")
	for i := 0; i < 4; i++ {
		h.tick(time.Minute)
		h.run()
	}
	if h.sys.rebooted != 0 {
		t.Fatal("rebooted while the disk fails to read")
	}
	k := h.kinds()
	if len(k) != 2 || k[0] != EventReadOnly || k[1] != EventRebootBlocked {
		t.Fatalf("events %v (each reason is told once)", k)
	}
	if !h.status().ReadOnly {
		t.Error("the status says read-only")
	}
	h.sys.readErr = nil
	h.tick(time.Minute)
	h.run() // first good read
	if h.sys.rebooted != 0 {
		t.Fatal("rebooted on one good read")
	}
	h.tick(time.Minute)
	h.run()
	if h.sys.rebooted != 1 {
		t.Fatalf("rebooted %d times", h.sys.rebooted)
	}
	// Never twice for the same failure, even if the reboot did not happen.
	for i := 0; i < 5; i++ {
		h.tick(time.Minute)
		h.run()
	}
	if h.sys.rebooted != 1 {
		t.Errorf("rebooted again: %d", h.sys.rebooted)
	}
	// The reason is in the state file, for after the boot.
	b, err := os.ReadFile(filepath.Join(h.w.U.StateDir, WatchdogStateFile))
	if err != nil || !strings.Contains(string(b), "fsck") {
		t.Errorf("state: %v %s", err, b)
	}
}

func TestWatchdogReadOnlyByWriteProbe(t *testing.T) {
	h := newWD(t)
	h.sys.writeErr = &os.PathError{Op: "open", Path: "x", Err: syscall.EROFS}
	h.run()
	h.tick(time.Minute)
	h.run()
	h.tick(time.Minute)
	h.run()
	if h.sys.rebooted != 1 {
		t.Errorf("a write that fails with EROFS is a read-only host: rebooted %d", h.sys.rebooted)
	}
	// Another write error is a failing disk, not a read-only one.
	h2 := newWD(t)
	h2.sys.writeErr = &os.PathError{Op: "write", Path: "x", Err: syscall.EIO}
	for i := 0; i < 4; i++ {
		h2.run()
		h2.tick(time.Minute)
	}
	if h2.sys.rebooted != 0 || h2.status().ReadOnly {
		t.Error("EIO is not a read-only filesystem")
	}
}

func TestWatchdogRebootGuards(t *testing.T) {
	run := func(t *testing.T, h *wdHarness) []string {
		h.readOnly()
		for i := 0; i < 4; i++ {
			h.run()
			h.tick(time.Minute)
		}
		return h.kinds()
	}
	t.Run("uptime under 6 hours", func(t *testing.T) {
		h := newWD(t)
		h.sys.uptime = 5 * time.Hour
		k := run(t, h)
		if h.sys.rebooted != 0 || k[len(k)-1] != EventRebootBlocked {
			t.Errorf("rebooted %d, events %v", h.sys.rebooted, k)
		}
	})
	t.Run("rebooted under 6 hours ago", func(t *testing.T) {
		h := newWD(t)
		h.run()
		h.w.U.Now = func() time.Time { return h.now }
		s := h.w.loadState()
		s.LastReboot = h.now.Add(-time.Hour)
		if err := h.w.save(s); err != nil {
			t.Fatal(err)
		}
		run(t, h)
		if h.sys.rebooted != 0 {
			t.Error("rebooted twice within 6 hours")
		}
	})
	t.Run("switch off", func(t *testing.T) {
		h := newWD(t)
		h.setConfig(WatchdogConfig{Restart: true, Reboot: false, Check: true})
		run(t, h)
		if h.sys.rebooted != 0 {
			t.Error("rebooted with the switch off")
		}
	})
	t.Run("the marker of this boot", func(t *testing.T) {
		h := newWD(t)
		h.sys.marked = true
		run(t, h)
		if h.sys.rebooted != 0 {
			t.Error("rebooted although this boot already asked")
		}
	})
	t.Run("the state cannot be written", func(t *testing.T) {
		// A read-only disk: the reboot goes ahead on the marker alone.
		h := newWD(t)
		h.readOnly()
		if err := os.MkdirAll(h.w.U.StateDir, 0o700); err != nil {
			t.Fatal(err)
		}
		if err := os.Chmod(h.w.U.StateDir, 0o500); err != nil {
			t.Fatal(err)
		}
		defer os.Chmod(h.w.U.StateDir, 0o700) //nolint:errcheck
		if os.Geteuid() == 0 {
			t.Skip("root writes anyway")
		}
		for i := 0; i < 4; i++ {
			h.run()
			h.tick(time.Minute)
		}
		if h.sys.rebooted != 1 {
			t.Errorf("rebooted %d times", h.sys.rebooted)
		}
	})
}

// On a disk that cannot be written the watchdog still takes the lock on the
// lock file as it is, and waits while an upgrade holds it.
func TestWatchdogLockOnAReadOnlyDisk(t *testing.T) {
	if os.Geteuid() == 0 {
		t.Skip("root writes anyway")
	}
	u := newWD(t).w.U
	if err := os.MkdirAll(u.StateDir, 0o700); err != nil {
		t.Fatal(err)
	}
	path := filepath.Join(u.StateDir, "lock")
	if err := os.WriteFile(path, nil, 0o400); err != nil {
		t.Fatal(err)
	}
	if err := os.Chmod(u.StateDir, 0o500); err != nil {
		t.Fatal(err)
	}
	defer os.Chmod(u.StateDir, 0o700) //nolint:errcheck
	unlock, err := u.lockOnAnyDisk()
	if err != nil || u.held == nil {
		t.Fatalf("free lock: %v", err)
	}
	unlock()

	other, err := os.Open(path)
	if err != nil {
		t.Fatal(err)
	}
	defer other.Close()
	if err := syscall.Flock(int(other.Fd()), syscall.LOCK_EX|syscall.LOCK_NB); err != nil {
		t.Fatal(err)
	}
	if _, err := u.lockOnAnyDisk(); !errors.Is(err, errLockHeld) {
		t.Errorf("held lock: %v", err)
	}
}

func TestWatchdogAfterABootChecksPostgres(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{healthy("postgres")}
	h.run() // first run on this host: nothing owed
	if h.sys.checks != 0 || len(h.kinds()) != 0 {
		t.Fatalf("first run: checks %d, events %v", h.sys.checks, h.kinds())
	}
	h.sys.boot = "boot-2"
	h.sys.evidence = "EXT4-fs (sda1): orphan cleanup on readonly fs / recovery complete"
	h.sys.integrity = IntegrityResult{Checksums: "on", OK: true}
	h.tick(10 * time.Minute)
	h.run()
	if h.sys.checks != 1 {
		t.Fatalf("checks %d", h.sys.checks)
	}
	k := h.kinds()
	if len(k) != 2 || k[0] != EventHostRestarted || k[1] != EventIntegrityOK {
		t.Fatalf("events %v", k)
	}
	if st := h.status(); st.Checksums != "on" || !strings.Contains(st.Events[0].Summary, "recovery complete") {
		t.Errorf("status %+v", st)
	}
	// Once only.
	h.tick(time.Minute)
	h.run()
	if h.sys.checks != 1 {
		t.Errorf("checked again: %d", h.sys.checks)
	}
}

func TestWatchdogIntegrityWaitsForPostgresAndReportsProblems(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{unhealthy("postgres")}
	h.run()
	h.sys.boot = "boot-2"
	h.sys.evidence = "recovery complete"
	h.run()
	if h.sys.checks != 0 {
		t.Fatal("checked while PostgreSQL is unhealthy")
	}
	h.sys.containers = []Container{healthy("postgres")}
	h.sys.integrity = IntegrityResult{Checksums: "off", Output: "heap table easyrmm.public.devices, block 12: invalid page"}
	h.tick(time.Minute)
	h.run()
	last := h.status().Events[len(h.status().Events)-1]
	if last.Kind != EventIntegrityFailed || last.Severity != SeverityCritical || !strings.Contains(last.Summary, "invalid page") || !strings.Contains(last.Summary, "checksums off") {
		t.Errorf("event %+v", last)
	}
	// A check that cannot run is tried again, then reported.
	h2 := newWD(t)
	h2.sys.containers = []Container{healthy("postgres")}
	h2.run()
	h2.sys.boot, h2.sys.evidence = "boot-2", "recovery complete"
	h2.sys.integrityEr = errors.New("PostgreSQL does not answer")
	for i := 0; i < integrityTries+2; i++ {
		h2.tick(time.Minute)
		h2.run()
	}
	if h2.sys.checks != integrityTries {
		t.Errorf("tried %d times", h2.sys.checks)
	}
	if k := h2.kinds(); k[len(k)-1] != EventIntegrityFailed {
		t.Errorf("events %v", k)
	}
}

func TestWatchdogCheckOffAndCleanBoot(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{healthy("postgres")}
	h.run()
	h.sys.boot = "boot-2" // a clean reboot: no evidence, no reason
	h.run()
	if h.sys.checks != 0 {
		t.Error("checked after a clean reboot")
	}
	if st := h.status(); len(st.Events) != 1 || st.Events[0].Recovery {
		t.Errorf("a clean reboot is told, quietly: %+v", st.Events)
	}
	h.setConfig(WatchdogConfig{Restart: true, Reboot: true, Check: false})
	h.sys.boot, h.sys.evidence = "boot-3", "recovery complete"
	h.run()
	if h.sys.checks != 0 {
		t.Error("checked with the switch off")
	}
}

func TestWatchdogToldAfterItsOwnReboot(t *testing.T) {
	h := newWD(t)
	h.sys.containers = []Container{healthy("postgres")}
	h.run()
	h.readOnly()
	for i := 0; i < 3; i++ {
		h.tick(time.Minute)
		h.run()
	}
	if h.sys.rebooted != 1 {
		t.Fatal("no reboot")
	}
	// The host comes back: a new boot, a writable disk.
	h.sys.boot, h.sys.uptime, h.sys.marked = "boot-2", time.Minute, false
	h.sys.mounts = []Mount{{Point: "/", Options: []string{"rw"}}}
	h.sys.integrity = IntegrityResult{Checksums: "on", OK: true}
	h.tick(5 * time.Minute)
	h.run()
	var told bool
	for _, e := range h.status().Events {
		if e.Kind == EventHostRestarted && strings.Contains(e.Summary, "fsck") && e.Recovery {
			told = true
		}
	}
	if !told || h.sys.checks != 1 {
		t.Errorf("told %v, checks %d, events %v", told, h.sys.checks, h.kinds())
	}
	if h.status().ReadOnly {
		t.Error("still read-only")
	}
}

func TestWatchdogConfigRequest(t *testing.T) {
	h := newWD(t)
	u := h.w.U
	if c := u.LoadWatchdogConfig(); !c.Restart || !c.Reboot || !c.Check {
		t.Fatalf("default %+v", c)
	}
	body := `{"id":"x","action":"watchdog-config","restart":false,"reboot":true,"check":false,"by":"admin"}`
	if err := u.handleRequest(context.Background(), []byte(body), func() {}); err != nil {
		t.Fatal(err)
	}
	if c := u.LoadWatchdogConfig(); c.Restart || !c.Reboot || c.Check || c.By != "admin" {
		t.Errorf("config %+v", c)
	}
	if err := u.handleRequest(context.Background(), []byte(`{"action":"watchdog-config","restart":true}`), func() {}); err == nil {
		t.Error("a request naming one action only was accepted")
	}
}

func TestReplaceFromInstallsTheWatchdogUnits(t *testing.T) {
	dir := t.TempDir()
	deploy := filepath.Join(dir, "deploy")
	writeFile(t, filepath.Join(deploy, "updater", "easyrmm-updater-linux-"+runtime.GOARCH), "bin", 0o755)
	for _, u := range unitFiles {
		writeFile(t, filepath.Join(deploy, "updater", u), "unit", 0o644)
	}
	units := filepath.Join(dir, "units")
	if err := os.MkdirAll(units, 0o755); err != nil {
		t.Fatal(err)
	}
	var ran []string
	in := Install{Binary: filepath.Join(dir, "updater"), UnitDir: units, Systemctl: func(_ context.Context, args ...string) error {
		ran = append(ran, strings.Join(args, " "))
		return nil
	}}
	// A bundle from before the watchdog installs none.
	if err := in.replaceFrom(context.Background(), deploy); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(units, watchdogTimerUnit)); !os.IsNotExist(err) {
		t.Errorf("a timer from a bundle without one: %v", err)
	}
	writeFile(t, filepath.Join(deploy, "updater", watchdogServiceUnit), "[Service]\n", 0o644)
	if err := in.replaceFrom(context.Background(), deploy); err == nil {
		t.Error("a bundle with a service and no timer was accepted")
	}
	writeFile(t, filepath.Join(deploy, "updater", watchdogTimerUnit), "[Timer]\n", 0o644)
	if err := in.replaceFrom(context.Background(), deploy); err != nil {
		t.Fatal(err)
	}
	if b, err := os.ReadFile(filepath.Join(units, watchdogServiceUnit)); err != nil || string(b) != "[Service]\n" {
		t.Errorf("service %q %v", b, err)
	}
	if !slices.Contains(ran, "enable --now "+watchdogTimerUnit) {
		t.Errorf("systemctl ran %v", ran)
	}
}

func TestParseContainersOnlyTheDeployments(t *testing.T) {
	out := "server|/opt/a/deploy|running|Up 3 minutes (unhealthy)\n" +
		"postgres|/opt/a/deploy|running|Up 3 minutes (healthy)\n" +
		"server|/opt/other/deploy|running|Up 3 minutes (unhealthy)\n" +
		"easypatch-db-init|/opt/a/deploy|exited|Exited (0) 3 minutes ago\n" +
		"broken line\n"
	cs := parseContainers(out, "/opt/a/deploy")
	if len(cs) != 3 || !cs[0].Unhealthy || cs[1].Unhealthy || cs[2].Running {
		t.Errorf("%+v", cs)
	}
}

func TestParseMountsAndUnclean(t *testing.T) {
	ms, err := parseMounts(strings.NewReader("/dev/sda1 / ext4 ro,relatime,errors=remount-ro 0 0\ntmpfs /run tmpfs rw 0 0\nbad\n"))
	if err != nil || len(ms) != 2 || ms[0].Point != "/" || ms[0].Options[0] != "ro" {
		t.Errorf("%v %+v", err, ms)
	}
	log := "EXT4-fs (sda1): recovery complete\nunrelated\nEXT4-fs (sda1): 1 orphan inode deleted\n"
	if got := unclean(log); !strings.Contains(got, "recovery complete") || !strings.Contains(got, "orphan") {
		t.Errorf("%q", got)
	}
	if unclean("all quiet\n") != "" {
		t.Error("evidence from nothing")
	}
}

func TestSystemWatchdogLocalPieces(t *testing.T) {
	dir := t.TempDir()
	proc := filepath.Join(dir, "proc")
	if err := os.MkdirAll(filepath.Join(proc, "sys", "kernel", "random"), 0o755); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(proc, "uptime"), []byte("90.50 80.00\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(proc, "sys", "kernel", "random", "boot_id"), []byte("abc\n"), 0o644); err != nil {
		t.Fatal(err)
	}
	probe := filepath.Join(dir, "file")
	if err := os.WriteFile(probe, []byte("data"), 0o644); err != nil {
		t.Fatal(err)
	}
	s := &SystemWatchdog{ProcDir: proc, MarkerPath: filepath.Join(dir, "marker"), ProbeFiles: []string{probe, filepath.Join(dir, "missing")}}
	if up, err := s.Uptime(); err != nil || up != 90500*time.Millisecond {
		t.Errorf("uptime %v %v", up, err)
	}
	if id, err := s.BootID(); err != nil || id != "abc" {
		t.Errorf("boot id %q %v", id, err)
	}
	if err := s.ReadProbe(context.Background()); err != nil {
		t.Errorf("read probe: %v", err)
	}
	if err := s.WriteProbe(dir); err != nil {
		t.Errorf("write probe: %v", err)
	}
	if err := s.WriteProbe(filepath.Join(dir, "nowhere")); err == nil {
		t.Error("a write probe in a missing directory passed")
	}
	if fresh, err := s.MarkRebooting(); !fresh || err != nil {
		t.Errorf("mark %v %v", fresh, err)
	}
	if fresh, err := s.MarkRebooting(); fresh || err != nil {
		t.Errorf("second mark %v %v", fresh, err)
	}
	s.Systemctl = func(_ context.Context, args ...string) error {
		if strings.Join(args, " ") != "reboot" {
			t.Errorf("systemctl %v", args)
		}
		return nil
	}
	if err := s.Reboot(context.Background()); err != nil {
		t.Error(err)
	}
	if _, err := s.Mounts(); err == nil {
		t.Error("mounts of a fake /proc")
	}
}

// docker answers the watchdog's commands in a test.
type dockerScript struct {
	calls [][]string
	out   map[string]string
	err   map[string]error
}

func (d *dockerScript) Run(_ context.Context, _ string, _ []byte, args ...string) ([]byte, error) {
	d.calls = append(d.calls, args)
	key := strings.Join(args, " ")
	for k, e := range d.err {
		if strings.Contains(key, k) {
			return []byte("partial"), e
		}
	}
	for k, o := range d.out {
		if strings.Contains(key, k) {
			return []byte(o), nil
		}
	}
	return nil, nil
}

func TestSystemWatchdogDocker(t *testing.T) {
	d := &dockerScript{out: map[string]string{"SHOW data_checksums": "on\n", "ps -a": "server|/d|running|Up (unhealthy)\n"}}
	s := &SystemWatchdog{Docker: Docker{R: d}}
	cs, err := s.Containers(context.Background(), "/d")
	if err != nil || len(cs) != 1 || !cs[0].Unhealthy {
		t.Fatalf("%v %+v", err, cs)
	}
	if err := s.Restart(context.Background(), "/d", "server"); err != nil {
		t.Fatal(err)
	}
	if got := strings.Join(d.calls[len(d.calls)-1], " "); got != "compose restart server" {
		t.Errorf("%s", got)
	}
	res, err := s.Integrity(context.Background(), "/d")
	if err != nil || !res.OK || res.Checksums != "on" {
		t.Errorf("%+v %v", res, err)
	}
	// Exit status 2 is a problem found; anything else is a check that did not run.
	d.err = map[string]error{"pg_amcheck": errors.New("docker compose exec: exit status 2: heap table is corrupt")}
	res, err = s.Integrity(context.Background(), "/d")
	if err != nil || res.OK || !strings.Contains(res.Output, "corrupt") {
		t.Errorf("%+v %v", res, err)
	}
	d.err = map[string]error{"pg_amcheck": errors.New("docker compose exec: exit status 1: connection refused")}
	if _, err = s.Integrity(context.Background(), "/d"); err == nil {
		t.Error("a check that could not connect is not a finding")
	}
	d.err = map[string]error{"SHOW data_checksums": errors.New("down")}
	if _, err = s.Integrity(context.Background(), "/d"); err == nil {
		t.Error("no answer from PostgreSQL")
	}
}
