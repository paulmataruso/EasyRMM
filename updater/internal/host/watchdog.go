package host

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io/fs"
	"slices"
	"strings"
	"time"
)

// The host watchdog (ADR-0097): a run every minute, as root, beside the
// updater. It restarts a service that stays unhealthy, reboots a host whose
// root filesystem went read-only once the disk reads back, checks PostgreSQL
// after an unclean stop, and tells the console what it did through
// watchdog.json in the status directory. This file is its decisions; the
// host's side (Docker, mounts, probes, reboot) is WatchdogSys, so that the
// tests replace it.

// Files and names of the watchdog.
const (
	// WatchdogStatusFile is what the console reads: the events and the
	// settings in force.
	WatchdogStatusFile = "watchdog.json"
	// WatchdogStateFile is the watchdog's own memory, in the state directory.
	WatchdogStateFile = "watchdog.json"
	// WatchdogConfigFile holds what the console set, in the state directory.
	WatchdogConfigFile = "watchdog-config.json"
	// WatchdogAction is the console request that sets the watchdog's switches.
	WatchdogAction = "watchdog-config"
)

// The watchdog's limits (ADR-0097).
const (
	// unhealthyAfter is how long a service must stay unhealthy before it is
	// restarted.
	unhealthyAfter = 3 * time.Minute
	// restartsPerHour caps the restarts of one service; then the watchdog
	// stops and reports.
	restartsPerHour = 3
	// restartBackoff is the wait after the first restart; it doubles.
	restartBackoff = 5 * time.Minute
	// rebootInterval is the least time between two reboots the watchdog asks
	// for, and the least uptime it reboots after.
	rebootInterval = 6 * time.Hour
	// readsBeforeReboot is how many runs in a row the disk must read back
	// fine, with the filesystem still read-only, before the reboot.
	readsBeforeReboot = 2
	// maxEvents is how many events the status file keeps.
	maxEvents = 50
	// integrityTries is how many runs try an integrity check that could not
	// run (PostgreSQL not ready) before it is reported as not done.
	integrityTries = 10
	// integrityTimeout bounds one integrity check.
	integrityTimeout = 20 * time.Minute
	// restartTimeout bounds one `docker compose restart`.
	restartTimeout = 4 * time.Minute
)

// Event kinds.
const (
	EventServiceRestarted = "service_restarted"
	EventRestartFailed    = "service_restart_failed"
	EventServiceGaveUp    = "service_gave_up"
	EventReadOnly         = "readonly_detected"
	EventRebootBlocked    = "reboot_blocked"
	EventRebootRequested  = "reboot_requested"
	EventHostRestarted    = "host_restarted"
	EventIntegrityOK      = "integrity_ok"
	EventIntegrityFailed  = "integrity_failed"
)

// Event severities.
const (
	SeverityInfo     = "info"
	SeverityWarning  = "warning"
	SeverityCritical = "critical"
)

// WatchdogConfig is what the console sets: whether each action is on. A host
// with no file has all three on.
type WatchdogConfig struct {
	// Restart restarts a service that stays unhealthy.
	Restart bool `json:"restart"`
	// Reboot reboots the host when its root filesystem is read-only.
	Reboot bool `json:"reboot"`
	// Check checks PostgreSQL after an unclean stop.
	Check   bool      `json:"check"`
	Updated time.Time `json:"updated,omitempty"`
	By      string    `json:"by,omitempty"`
}

func defaultWatchdogConfig() WatchdogConfig {
	return WatchdogConfig{Restart: true, Reboot: true, Check: true}
}

// WatchdogEvent is one thing the watchdog did or found.
type WatchdogEvent struct {
	// ID is unique: the time, the kind and the service.
	ID   string    `json:"id"`
	At   time.Time `json:"at"`
	Kind string    `json:"kind"`
	// Severity is info, warning or critical.
	Severity string `json:"severity"`
	Service  string `json:"service,omitempty"`
	Summary  string `json:"summary"`
	// Recovery marks an event the console tells people about: the
	// watchdog recovered something, or could not.
	Recovery bool `json:"recovery"`
}

// WatchdogStatus is watchdog.json in the status directory.
type WatchdogStatus struct {
	// Updated is when the watchdog last ran.
	Updated time.Time      `json:"updated"`
	Config  WatchdogConfig `json:"config"`
	// ReadOnly is true while the root filesystem is read-only.
	ReadOnly bool `json:"readOnly"`
	// Checksums is PostgreSQL's data_checksums as the last integrity check
	// saw it: on, off or unknown.
	Checksums string          `json:"checksums,omitempty"`
	Events    []WatchdogEvent `json:"events"`
}

// Container is one container of the deployment.
type Container struct {
	Service   string
	Running   bool
	Unhealthy bool
}

// Mount is a line of /proc/self/mounts.
type Mount struct {
	Point   string
	Options []string
}

// IntegrityResult is what an integrity check found.
type IntegrityResult struct {
	// Checksums is data_checksums: "on", "off" or "unknown".
	Checksums string
	OK        bool
	// Output is the end of pg_amcheck's output when it found a problem.
	Output string
}

// WatchdogSys is what the watchdog needs of the host.
type WatchdogSys interface {
	// Containers lists the containers of the deployment in dir.
	Containers(ctx context.Context, dir string) ([]Container, error)
	// Restart restarts one service of the deployment in dir.
	Restart(ctx context.Context, dir, service string) error
	// Mounts lists the mounts of the host.
	Mounts() ([]Mount, error)
	// WriteProbe writes, syncs and removes a file on the root filesystem; an
	// error wraps the cause (fs.ErrPermission is not used: EROFS is detected
	// with errors.Is(err, syscall.EROFS)).
	WriteProbe(dir string) error
	// ReadProbe reads data back from the disk, not from the cache.
	ReadProbe(ctx context.Context) error
	// Uptime is how long the host has run.
	Uptime() (time.Duration, error)
	// BootID identifies this boot.
	BootID() (string, error)
	// MarkRebooting creates the marker, in memory that does not survive a
	// reboot, that says a reboot was asked for in this boot. It reports
	// false when the marker exists.
	MarkRebooting() (bool, error)
	// Reboot reboots the host.
	Reboot(ctx context.Context) error
	// BootEvidence says what the kernel's log of this boot shows of an
	// unclean stop, "" when nothing.
	BootEvidence(ctx context.Context) string
	// Integrity checks the main PostgreSQL's databases.
	Integrity(ctx context.Context, dir string) (IntegrityResult, error)
}

// Watchdog runs the host watchdog.
type Watchdog struct {
	U   *Updater
	Sys WatchdogSys
}

type svcTrack struct {
	FirstSeen   time.Time   `json:"firstSeen"`
	Restarts    []time.Time `json:"restarts,omitempty"`
	GaveUp      bool        `json:"gaveUp,omitempty"`
	FailedTold  bool        `json:"failedTold,omitempty"`
	LastRestart time.Time   `json:"lastRestart,omitempty"`
}

type roTrack struct {
	FirstSeen time.Time `json:"firstSeen"`
	ReadsOK   int       `json:"readsOk"`
	// Told is the reason the last reboot-blocked event gave, so that one
	// reason is told once.
	Told string `json:"told,omitempty"`
}

// wdState is the watchdog's memory: <state dir>/watchdog.json, root's.
type wdState struct {
	BootID string `json:"bootId,omitempty"`
	// Unhealthy tracks the services seen unhealthy.
	Unhealthy map[string]*svcTrack `json:"unhealthy,omitempty"`
	ReadOnly  *roTrack             `json:"readOnly,omitempty"`
	// LastReboot is when the watchdog last asked for a reboot, and Why.
	LastReboot time.Time `json:"lastReboot,omitempty"`
	// CheckBoot is the boot an integrity check is owed for; CheckTries counts
	// the runs that could not do it.
	CheckBoot  string `json:"checkBoot,omitempty"`
	CheckTries int    `json:"checkTries,omitempty"`
	Checksums  string `json:"checksums,omitempty"`
	// Pending is why the watchdog asked for the reboot that is under way, told
	// after the boot when the write that recorded it got through.
	Pending *pendingReboot  `json:"pending,omitempty"`
	Events  []WatchdogEvent `json:"events,omitempty"`
}

type pendingReboot struct {
	At  time.Time `json:"at"`
	Why string    `json:"why"`
}

func (u *Updater) watchdogConfigPath() string { return u.StateDir + "/" + WatchdogConfigFile }

// LoadWatchdogConfig reads the console's settings; a host with none has
// every action on.
func (u *Updater) LoadWatchdogConfig() WatchdogConfig {
	data, err := readOwnFile(u.watchdogConfigPath(), 4096)
	if err != nil {
		if !errors.Is(err, fs.ErrNotExist) {
			u.Log.Warn("the watchdog's settings cannot be read, so every action is on", "error", err)
		}
		return defaultWatchdogConfig()
	}
	c := defaultWatchdogConfig()
	if json.Unmarshal(data, &c) != nil {
		u.Log.Warn("the watchdog's settings are not JSON, so every action is on")
		return defaultWatchdogConfig()
	}
	return c
}

// watchdogRequest is the console's request that sets the switches.
type watchdogRequest struct {
	ID      string `json:"id"`
	Restart *bool  `json:"restart"`
	Reboot  *bool  `json:"reboot"`
	Check   *bool  `json:"check"`
	By      string `json:"by"`
}

func (u *Updater) handleWatchdogConfig(data []byte) error {
	var r watchdogRequest
	if err := json.Unmarshal(data, &r); err != nil {
		return err
	}
	if r.Restart == nil || r.Reboot == nil || r.Check == nil {
		return errors.New("the watchdog's settings name all three actions")
	}
	if err := ensureRootDir(u.StateDir, 0o700); err != nil {
		return err
	}
	c := WatchdogConfig{Restart: *r.Restart, Reboot: *r.Reboot, Check: *r.Check, Updated: u.now(), By: cleanBy(r.By)}
	out, err := json.MarshalIndent(c, "", "  ")
	if err != nil {
		return err
	}
	u.Log.Info("the console set the watchdog", "restart", c.Restart, "reboot", c.Reboot, "check", c.Check, "by", c.By)
	return writeFileAtomic(u.watchdogConfigPath(), append(out, '\n'), 0o600)
}

func (w *Watchdog) loadState() *wdState {
	s := &wdState{}
	data, err := readOwnFile(w.U.StateDir+"/"+WatchdogStateFile, 1<<20)
	if err == nil && json.Unmarshal(data, s) != nil {
		w.U.Log.Warn("the watchdog's state is not JSON; starting again")
		s = &wdState{}
	}
	if err != nil && !errors.Is(err, fs.ErrNotExist) {
		w.U.Log.Warn("the watchdog's state cannot be read; starting again", "error", err)
	}
	if s.Unhealthy == nil {
		s.Unhealthy = map[string]*svcTrack{}
	}
	return s
}

// save writes the state; on a read-only disk it fails, which is logged once
// by the caller and otherwise ignored.
func (w *Watchdog) save(s *wdState) error {
	data, err := json.MarshalIndent(s, "", "  ")
	if err != nil {
		return err
	}
	if err := ensureRootDir(w.U.StateDir, 0o700); err != nil {
		return err
	}
	return writeFileAtomic(w.U.StateDir+"/"+WatchdogStateFile, append(data, '\n'), 0o600)
}

func (w *Watchdog) event(s *wdState, kind, severity, service, summary string, recovery bool) {
	at := w.U.now()
	id := at.Format("20060102T150405Z") + "-" + kind
	if service != "" {
		id += "-" + service
	}
	e := WatchdogEvent{ID: id, At: at, Kind: kind, Severity: severity, Service: service, Summary: summary, Recovery: recovery}
	w.U.Log.Warn("watchdog", "event", kind, "service", service, "summary", summary)
	s.Events = append(s.Events, e)
	if len(s.Events) > maxEvents {
		s.Events = slices.Clone(s.Events[len(s.Events)-maxEvents:])
	}
}

// Run is one run of the watchdog. It returns an error only for something it
// could not even try; what it found is in the events.
func (w *Watchdog) Run(ctx context.Context) error {
	u := w.U
	cfg := u.LoadWatchdogConfig()
	d, derr := u.openDeployment()
	s := w.loadState()
	now := u.now()
	var readOnly bool

	unlock, lerr := u.lockOnAnyDisk()
	switch {
	case lerr == nil:
		readOnly = w.guarded(ctx, cfg, s, d, derr, now)
		unlock()
	case errors.Is(lerr, errLockHeld):
		u.Log.Info("an upgrade, a rollback or setup.sh holds the updater's lock: the watchdog waits")
		// Only look: nothing is restarted or rebooted meanwhile.
		readOnly = w.readOnlyNow(s)
	default:
		return lerr
	}

	if serr := w.save(s); serr != nil {
		u.Log.Warn("the watchdog's state could not be written", "error", serr)
	}
	status := WatchdogStatus{Updated: now, Config: cfg, ReadOnly: readOnly, Checksums: s.Checksums, Events: s.Events}
	if status.Events == nil {
		status.Events = []WatchdogEvent{}
	}
	if derr == nil {
		if werr := statusDirOf(d.dataRoot).writeJSON(WatchdogStatusFile, status); werr != nil {
			u.Log.Warn("the watchdog's status could not be written", "error", werr)
		}
	}

	if derr == nil && cfg.Check && s.CheckBoot != "" {
		w.integrity(ctx, s, d, now)
		if serr := w.save(s); serr != nil {
			u.Log.Warn("the watchdog's state could not be written", "error", serr)
		}
		status.Checksums, status.Events = s.Checksums, s.Events
		if werr := statusDirOf(d.dataRoot).writeJSON(WatchdogStatusFile, status); werr != nil {
			u.Log.Warn("the watchdog's status could not be written", "error", werr)
		}
	}
	return nil
}

// guarded is what the watchdog does while it holds the updater's lock.
func (w *Watchdog) guarded(ctx context.Context, cfg WatchdogConfig, s *wdState, d *deployment, derr error, now time.Time) (readOnly bool) {
	u := w.U
	w.boot(ctx, cfg, s, now)
	readOnly = w.readOnly(ctx, cfg, s, d, now)
	if derr != nil {
		u.Log.Warn("the watchdog cannot read the deployment", "error", derr)
		return readOnly
	}
	if statusDirOf(d.dataRoot).Held() {
		return readOnly
	}
	w.services(ctx, cfg, s, d, now)
	return readOnly
}

// boot notices a new boot: it tells that the host restarted, and owes an
// integrity check.
func (w *Watchdog) boot(ctx context.Context, cfg WatchdogConfig, s *wdState, now time.Time) {
	id, err := w.Sys.BootID()
	if err != nil {
		w.U.Log.Warn("the boot ID cannot be read", "error", err)
		return
	}
	if s.BootID == id {
		return
	}
	first := s.BootID == ""
	s.BootID = id
	s.Unhealthy = map[string]*svcTrack{}
	s.ReadOnly = nil
	pending := s.Pending
	s.Pending = nil
	if first {
		// The watchdog's first run on this host: nothing is known of how the
		// last stop went.
		return
	}
	evidence := w.Sys.BootEvidence(ctx)
	unclean := evidence != "" || pending != nil
	switch {
	case pending != nil:
		w.event(s, EventHostRestarted, SeverityWarning, "", "The host restarted after the watchdog rebooted it: "+pending.Why, true)
	case evidence != "":
		w.event(s, EventHostRestarted, SeverityWarning, "", "The host restarted without a clean stop. The kernel says: "+evidence, true)
	default:
		w.event(s, EventHostRestarted, SeverityInfo, "", "The host restarted.", false)
	}
	if unclean && cfg.Check {
		s.CheckBoot, s.CheckTries = id, 0
	}
}

// readOnlyNow reports whether the root filesystem is read-only, changing
// nothing.
func (w *Watchdog) readOnlyNow(s *wdState) bool { return s.ReadOnly != nil }

// rootReadOnly says whether the root filesystem is read-only, by the mount
// options or by a write that fails with EROFS; the second return value is a
// write that failed otherwise (the disk is failing).
func (w *Watchdog) rootReadOnly() (ro bool, other error) {
	if ms, err := w.Sys.Mounts(); err == nil {
		for _, m := range ms {
			if m.Point == "/" && (slices.Contains(m.Options, "ro") || slices.Contains(m.Options, "emergency_ro")) {
				return true, nil
			}
		}
	}
	err := w.Sys.WriteProbe(w.U.StateDir)
	switch {
	case err == nil:
		return false, nil
	case isEROFS(err):
		return true, nil
	default:
		return false, err
	}
}

func (w *Watchdog) readOnly(ctx context.Context, cfg WatchdogConfig, s *wdState, d *deployment, now time.Time) bool {
	u := w.U
	ro, other := w.rootReadOnly()
	if other != nil {
		u.Log.Warn("the root filesystem does not take a write", "error", other)
	}
	if !ro {
		s.ReadOnly = nil
		return false
	}
	if s.ReadOnly == nil {
		s.ReadOnly = &roTrack{FirstSeen: now}
		w.event(s, EventReadOnly, SeverityCritical, "", "The host's root filesystem is read-only. The disk may have stopped answering for a while.", true)
	}
	if err := w.Sys.ReadProbe(ctx); err != nil {
		s.ReadOnly.ReadsOK = 0
		w.blocked(s, "the disk still fails to read ("+shorten(err.Error())+"), so a reboot would not help yet")
		return true
	}
	s.ReadOnly.ReadsOK++
	if s.ReadOnly.ReadsOK < readsBeforeReboot && w.save(s) != nil {
		// The count does not reach the next run when the state cannot be
		// written, so the reads it waits for are made now; the marker of this
		// boot still stops a second reboot.
		for s.ReadOnly.ReadsOK < readsBeforeReboot && w.Sys.ReadProbe(ctx) == nil {
			s.ReadOnly.ReadsOK++
		}
	}
	if s.ReadOnly.ReadsOK < readsBeforeReboot {
		return true
	}
	if !cfg.Reboot {
		w.blocked(s, "rebooting on a read-only filesystem is turned off in Settings > Updates > Watchdog")
		return true
	}
	if up, err := w.Sys.Uptime(); err != nil || up < rebootInterval {
		w.blocked(s, "the host started less than 6 hours ago, and the watchdog reboots at most once in 6 hours")
		return true
	}
	if !s.LastReboot.IsZero() && now.Sub(s.LastReboot) < rebootInterval {
		w.blocked(s, "the watchdog rebooted the host less than 6 hours ago")
		return true
	}
	fresh, err := w.Sys.MarkRebooting()
	if err != nil || !fresh {
		w.blocked(s, "a reboot was already asked for in this boot")
		return true
	}
	why := "the root filesystem was read-only and the disk reads fine again, so the host is rebooted for fsck to run"
	s.LastReboot = now
	s.Pending = &pendingReboot{At: now, Why: why}
	w.event(s, EventRebootRequested, SeverityCritical, "", "Rebooting the host: "+why+".", true)
	// The write is expected to fail on a read-only disk; the marker in
	// memory is what stops a second reboot.
	if err := w.save(s); err != nil {
		u.Log.Info("the reason for the reboot could not be written (the filesystem is read-only)", "error", err)
	}
	if d != nil {
		_ = statusDirOf(d.dataRoot).writeJSON(WatchdogStatusFile, WatchdogStatus{Updated: now, Config: cfg, ReadOnly: true, Checksums: s.Checksums, Events: s.Events})
	}
	if err := w.Sys.Reboot(ctx); err != nil {
		w.event(s, EventRebootBlocked, SeverityCritical, "", "The reboot command failed: "+shorten(err.Error()), true)
	}
	return true
}

// blocked tells why the reboot waits, once for each reason.
func (w *Watchdog) blocked(s *wdState, why string) {
	if s.ReadOnly == nil || s.ReadOnly.Told == why {
		return
	}
	s.ReadOnly.Told = why
	w.event(s, EventRebootBlocked, SeverityWarning, "", "The host is not rebooted: "+why+".", true)
}

// services restarts the services that stay unhealthy.
func (w *Watchdog) services(ctx context.Context, cfg WatchdogConfig, s *wdState, d *deployment, now time.Time) {
	u := w.U
	cs, err := w.Sys.Containers(ctx, d.dir)
	if err != nil {
		u.Log.Warn("the watchdog cannot list the containers", "error", err)
		return
	}
	seen := map[string]bool{}
	var due []string
	for _, c := range cs {
		if !c.Unhealthy {
			continue
		}
		seen[c.Service] = true
		t := s.Unhealthy[c.Service]
		if t == nil {
			t = &svcTrack{FirstSeen: now}
			s.Unhealthy[c.Service] = t
		}
		if t.GaveUp || !cfg.Restart || now.Sub(t.FirstSeen) < unhealthyAfter {
			continue
		}
		t.Restarts = slices.DeleteFunc(t.Restarts, func(at time.Time) bool { return now.Sub(at) >= time.Hour })
		if len(t.Restarts) >= restartsPerHour {
			t.GaveUp = true
			w.event(s, EventServiceGaveUp, SeverityCritical, c.Service,
				fmt.Sprintf("%s stayed unhealthy after %d restarts in an hour. The watchdog stops restarting it; look at its logs.", c.Service, len(t.Restarts)), true)
			continue
		}
		if len(t.Restarts) > 0 && now.Sub(t.LastRestart) < restartBackoff*time.Duration(1<<(len(t.Restarts)-1)) {
			continue
		}
		due = append(due, c.Service)
	}
	for svc := range s.Unhealthy {
		if !seen[svc] {
			delete(s.Unhealthy, svc)
		}
	}
	// The database and the keystore first: the rest depends on them.
	slices.SortStableFunc(due, func(a, b string) int { return rank(a) - rank(b) })
	for _, svc := range due {
		t := s.Unhealthy[svc]
		rctx, cancel := context.WithTimeout(ctx, restartTimeout)
		err := w.Sys.Restart(rctx, d.dir, svc)
		cancel()
		t.Restarts = append(t.Restarts, now)
		t.LastRestart = now
		if err != nil {
			if !t.FailedTold {
				t.FailedTold = true
				w.event(s, EventRestartFailed, SeverityWarning, svc, "Restarting "+svc+" failed: "+shorten(err.Error()), true)
			}
			continue
		}
		t.FailedTold = false
		w.event(s, EventServiceRestarted, SeverityWarning, svc,
			fmt.Sprintf("%s was unhealthy for %d minutes and was restarted (restart %d of %d allowed in an hour).", svc, int(now.Sub(t.FirstSeen).Minutes()), len(t.Restarts), restartsPerHour), true)
	}
}

func rank(svc string) int {
	switch {
	case strings.HasSuffix(svc, "postgres"), svc == "keystore":
		return 0
	}
	return 1
}

// integrity checks PostgreSQL once, after an unclean stop, when it runs.
func (w *Watchdog) integrity(ctx context.Context, s *wdState, d *deployment, now time.Time) {
	u := w.U
	cs, err := w.Sys.Containers(ctx, d.dir)
	ready := false
	if err == nil {
		for _, c := range cs {
			if c.Service == "postgres" && c.Running && !c.Unhealthy {
				ready = true
			}
		}
	}
	if !ready {
		return
	}
	// Not while an upgrade holds the lock: the check reads for minutes.
	unlock, lerr := u.lockOnAnyDisk()
	if lerr != nil {
		return
	}
	unlock()
	ictx, cancel := context.WithTimeout(ctx, integrityTimeout)
	defer cancel()
	res, err := w.Sys.Integrity(ictx, d.dir)
	if err != nil {
		s.CheckTries++
		u.Log.Warn("the integrity check could not run", "error", err, "tries", s.CheckTries)
		if s.CheckTries >= integrityTries {
			w.event(s, EventIntegrityFailed, SeverityWarning, "postgres", "PostgreSQL's integrity check could not run: "+shorten(err.Error()), true)
			s.CheckBoot = ""
		}
		return
	}
	s.CheckBoot, s.CheckTries = "", 0
	s.Checksums = res.Checksums
	sums := "data checksums " + res.Checksums
	if res.OK {
		w.event(s, EventIntegrityOK, SeverityInfo, "postgres", "PostgreSQL's integrity check after the unclean stop found no problem ("+sums+").", true)
		return
	}
	w.event(s, EventIntegrityFailed, SeverityCritical, "postgres", "PostgreSQL's integrity check after the unclean stop found a problem ("+sums+"): "+shorten(res.Output), true)
}

// shorten fits text in an event.
func shorten(s string) string {
	s = strings.Join(strings.Fields(s), " ")
	if r := []rune(s); len(r) > 300 {
		return string(r[:299]) + "…"
	}
	return s
}
