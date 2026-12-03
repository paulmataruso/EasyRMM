package logconfig

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"runtime"
	"slices"
	"strconv"
	"strings"
)

// Linux paths and keys (ADR-0060, Configuring logging).
const (
	RulesFile        = "/etc/audit/rules.d/60-easyrmm-logs.rules"
	rulesDir         = "/etc/audit/rules.d"
	JournalDir       = "/var/log/journal"
	AuditdMarker     = "/var/lib/easyrmm/auditd-installed"
	KeyPrefix        = "easyrmm-logs-"
	JobsKey          = KeyPrefix + "jobs"
	backlogWanted    = 8192
	unsetAuid        = "4294967295"
	defaultUIDMin    = 1000
	idRules          = "audit.rules"
	idBacklog        = "audit.backlog"
	idJournal        = "journal.persistent"
	idAuditdPackage  = "auditd.installed"
	journaldConfPath = "/etc/systemd/journald.conf"
)

// Facts are what the rules are generated for.
type Facts struct {
	// Exists says whether a path is on the computer; a watch is written only
	// for one that is.
	Exists func(string) bool
	// Arches are the system call tables the computer has: b64, b32.
	Arches []string
	// UIDMin is the first login user's ID, from /etc/login.defs.
	UIDMin int
	// JobsUID is the login UID of the jobs' user, when it exists (the jobs'
	// launcher makes it); nil writes no rule for jobs.
	JobsUID *int
}

// ArchesFor is the system call tables of a Go architecture.
func ArchesFor(goarch string) []string {
	switch goarch {
	case "amd64":
		return []string{"b64", "b32"}
	case "arm64", "ppc64le", "s390x", "riscv64", "mips64", "mips64le", "loong64":
		return []string{"b64"}
	}
	return []string{"b32"}
}

// watch is one watched path and the key its events carry.
type watch struct{ path, key string }

var watches = []watch{
	{"/etc/passwd", "identity"}, {"/etc/group", "identity"}, {"/etc/shadow", "identity"}, {"/etc/gshadow", "identity"},
	{"/etc/sudoers", "sudoers"}, {"/etc/sudoers.d/", "sudoers"},
	{"/etc/ssh/sshd_config", "ssh"}, {"/etc/ssh/sshd_config.d/", "ssh"},
	{"/etc/pam.d/", "pam"}, {"/etc/security/", "pam"},
	{"/etc/localtime", "time"}, {"/etc/adjtime", "time"},
	{"/etc/crontab", "cron"}, {"/etc/cron.d/", "cron"}, {"/etc/cron.daily/", "cron"}, {"/etc/cron.hourly/", "cron"},
	{"/etc/cron.weekly/", "cron"}, {"/etc/cron.monthly/", "cron"}, {"/var/spool/cron/", "cron"}, {"/var/spool/cron/crontabs/", "cron"},
	{"/etc/systemd/system/", "systemd"},
	{"/etc/ld.so.preload", "preload"},
	{"/root/.ssh/", "rootssh"},
	{"/etc/audit/", "auditconfig"}, {"/etc/libaudit.conf", "auditconfig"},
}

// Rules generates the rules file for a computer: fixed lines for what it has.
// Never -e, -f, -c, -i or auditd.conf.
func Rules(f Facts) string {
	var b strings.Builder
	b.WriteString("## EasyRMM: logging (ADR-0060). Generated for this computer; changes here are overwritten.\n")
	for _, w := range watches {
		if f.Exists != nil && f.Exists(strings.TrimSuffix(w.path, "/")) {
			fmt.Fprintf(&b, "-w %s -p wa -k %s%s\n", w.path, KeyPrefix, w.key)
		}
	}
	uidMin := f.UIDMin
	if uidMin <= 0 {
		uidMin = defaultUIDMin
	}
	for _, a := range f.Arches {
		fmt.Fprintf(&b, "-a always,exit -F arch=%s -S settimeofday -S clock_settime -S adjtimex -k %stime\n", a, KeyPrefix)
	}
	for _, a := range f.Arches {
		fmt.Fprintf(&b, "-a always,exit -F arch=%s -S init_module -S finit_module -S delete_module -k %smodules\n", a, KeyPrefix)
		fmt.Fprintf(&b, "-a always,exit -F arch=%s -S mount -S umount2 -k %smounts\n", a, KeyPrefix)
		fmt.Fprintf(&b, "-a always,exit -F arch=%s -S execve -C uid!=euid -F euid=0 -k %sprivileged\n", a, KeyPrefix)
		fmt.Fprintf(&b, "-a always,exit -F arch=%s -S execve -F auid>=%d -F auid!=%s -k %scommands\n", a, uidMin, unsetAuid, KeyPrefix)
		if f.JobsUID != nil {
			fmt.Fprintf(&b, "-a always,exit -F arch=%s -S execve -F auid=%d -k %s\n", a, *f.JobsUID, JobsKey)
		}
	}
	return b.String()
}

// keyCounts counts the rules of each easyrmm-logs-* key in a rules file.
func keyCounts(rules string) map[string]int {
	out := map[string]int{}
	for _, l := range strings.Split(rules, "\n") {
		if k := lineKey(l); k != "" {
			out[k]++
		}
	}
	return out
}

var keyRE = regexp.MustCompile(`(?:-k |key=)(easyrmm-logs-[a-z]+)`)

func lineKey(l string) string {
	if m := keyRE.FindStringSubmatch(l); m != nil {
		return m[1]
	}
	return ""
}

// Linux configures a Linux computer's logging.
type Linux struct {
	// Root prefixes every path; empty is the computer's own.
	Root  string
	Run   Runner
	Look  func(string) bool
	Store *Store
	// JobsUID returns the jobs' user's login UID, if there is such a user.
	JobsUID func() (int, bool)
}

func (l *Linux) path(p string) string { return filepath.Join(l.Root, p) }

func (l *Linux) run(ctx context.Context, name string, args ...string) (string, error) {
	if l.Run == nil {
		return SystemRunner(ctx, name, args...)
	}
	return l.Run(ctx, name, args...)
}

func (l *Linux) has(name string) bool {
	if l.Look != nil {
		return l.Look(name)
	}
	_, err := exec.LookPath(name)
	return err == nil
}

func (l *Linux) exists(p string) bool { _, err := os.Stat(l.path(p)); return err == nil }

func (l *Linux) container(ctx context.Context) bool {
	out, err := l.run(ctx, "systemd-detect-virt", "--container")
	return err == nil && trim(out) != "" && trim(out) != "none"
}

func (l *Linux) uidMin() int {
	b, err := os.ReadFile(l.path("/etc/login.defs"))
	if err != nil {
		return defaultUIDMin
	}
	for _, line := range strings.Split(string(b), "\n") {
		f := strings.Fields(line)
		if len(f) == 2 && f[0] == "UID_MIN" {
			if n, err := strconv.Atoi(f[1]); err == nil && n > 0 {
				return n
			}
		}
	}
	return defaultUIDMin
}

func hash(s string) string { h := sha256.Sum256([]byte(s)); return hex.EncodeToString(h[:]) }

// Apply sets the computer's logging and records every change.
func (l *Linux) Apply(ctx context.Context) Report {
	var rep Report
	rec := l.Store.Load()
	l.journal(ctx, &rep, &rec)
	switch {
	case l.container(ctx):
		rep.add("auditd", StatusSkipped, "this is a container: the audit subsystem is the host's")
	default:
		if l.auditd(ctx, &rep, &rec) {
			l.rules(ctx, &rep, &rec)
		}
	}
	if err := l.Store.Save(rec); err != nil {
		rep.add("record", StatusFailed, "could not save what was changed: "+err.Error())
	}
	return rep
}

// journalStorage is the journal's Storage= setting, "" when none is set.
func (l *Linux) journalStorage() string {
	files := []string{journaldConfPath}
	if es, err := os.ReadDir(l.path("/etc/systemd/journald.conf.d")); err == nil {
		for _, e := range es {
			if strings.HasSuffix(e.Name(), ".conf") {
				files = append(files, "/etc/systemd/journald.conf.d/"+e.Name())
			}
		}
	}
	val := ""
	for _, f := range files {
		b, err := os.ReadFile(l.path(f))
		if err != nil {
			continue
		}
		for _, line := range strings.Split(string(b), "\n") {
			line = trim(line)
			if v, ok := strings.CutPrefix(line, "Storage="); ok {
				val = trim(v)
			}
		}
	}
	return strings.ToLower(val)
}

func (l *Linux) journal(ctx context.Context, rep *Report, rec *Record) {
	if l.exists(JournalDir) {
		rep.add(idJournal, StatusInPlace, "the journal is kept on disk")
		return
	}
	switch s := l.journalStorage(); s {
	case "", "auto":
	default:
		rep.add(idJournal, StatusManaged, "journald's Storage is "+s+"; left as it is")
		return
	}
	if err := os.MkdirAll(l.path(JournalDir), 0o755); err != nil { //nolint:gosec // journald's own directory is world-readable
		rep.add(idJournal, StatusFailed, err.Error())
		return
	}
	rec.put(Change{ID: idJournal, Target: JournalDir, Absent: true, Set: "dir"})
	if l.Root == "" {
		_, _ = l.run(ctx, "systemd-tmpfiles", "--create", "--prefix", JournalDir)
		if out, err := l.run(ctx, "journalctl", "--flush"); err != nil {
			rep.add(idJournal, StatusFailed, "the journal could not be flushed to disk: "+errText(out, err))
			return
		}
	}
	rep.add(idJournal, StatusSet, "the journal is now kept on disk")
}

// auditd makes sure auditd is there and running; false means the rules
// cannot be loaded (reported).
func (l *Linux) auditd(ctx context.Context, rep *Report, rec *Record) bool {
	if !l.has("auditctl") {
		var install []string
		switch {
		case l.has("apt-get"):
			install = []string{"env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "install", "-y", "auditd"}
		case l.has("dnf"):
			install = []string{"dnf", "install", "-y", "audit"}
		case l.has("yum"):
			install = []string{"yum", "install", "-y", "audit"}
		default:
			rep.add("auditd", StatusFailed, "auditd is not installed and no package manager was found")
			return false
		}
		before := l.packageNames(ctx)
		if out, err := l.run(ctx, install[0], install[1:]...); err != nil {
			rep.add("auditd", StatusFailed, "installing auditd failed: "+errText(out, err))
			return false
		}
		rec.put(Change{ID: idAuditdPackage, Target: "auditd", Absent: true, Set: "installed"})
		if err := l.markAuditd(ctx, before); err != nil {
			rep.add("auditd", StatusSet, "auditd was installed; "+AuditdMarker+" could not be written ("+err.Error()+"), so it stays when logging is undone")
		} else {
			rep.add("auditd", StatusSet, "auditd was installed; "+AuditdMarker+" says EasyRMM did")
		}
	}
	if out, err := l.run(ctx, "systemctl", "enable", "--now", "auditd"); err != nil {
		rep.add("auditd", StatusFailed, "auditd could not be started: "+errText(out, err))
		return false
	}
	return true
}

var (
	enabledRE = regexp.MustCompile(`(?m)^enabled\s+(\d+)`)
	backlogRE = regexp.MustCompile(`(?m)^backlog_limit\s+(\d+)`)
)

func (l *Linux) rules(ctx context.Context, rep *Report, rec *Record) {
	facts := Facts{
		Exists: func(p string) bool { return l.exists(p) },
		Arches: ArchesFor(runtime.GOARCH), UIDMin: l.uidMin(),
	}
	if l.JobsUID != nil {
		if uid, ok := l.JobsUID(); ok {
			facts.JobsUID = &uid
		}
	}
	status, _ := l.run(ctx, "auditctl", "-s")
	body := Rules(facts)
	backlog := 0
	if m := backlogRE.FindStringSubmatch(status); m != nil {
		backlog, _ = strconv.Atoi(m[1])
		if backlog > 0 && backlog < backlogWanted {
			body += fmt.Sprintf("-b %d\n", backlogWanted)
		}
	}
	file := l.path(RulesFile)
	prev, perr := os.ReadFile(file) //nolint:gosec // a fixed audit rules file
	if perr == nil && string(prev) == body && l.loaded(ctx, body) == nil {
		rep.add(idRules, StatusInPlace, "the audit rules are loaded")
		return
	}
	if err := os.MkdirAll(filepath.Dir(file), 0o750); err != nil {
		rep.add(idRules, StatusFailed, err.Error())
		return
	}
	if err := os.WriteFile(file, []byte(body), 0o640); err != nil { //nolint:gosec // auditd rules are root-owned and group-readable
		rep.add(idRules, StatusFailed, err.Error())
		return
	}
	change := Change{ID: idRules, Target: RulesFile, Set: hash(body)}
	if perr != nil {
		change.Absent = true
	} else {
		change.Before = string(prev)
	}
	if m := enabledRE.FindStringSubmatch(status); m != nil && m[1] == "2" {
		rec.put(change)
		rep.add(idRules, StatusSet, "the audit rules are immutable until the next restart: the file is written and loads then")
		return
	}
	if out, err := l.run(ctx, "augenrules", "--load"); err != nil {
		l.revert(ctx, file, change, perr == nil)
		rep.add(idRules, StatusFailed, "the audit rules did not load, and the previous rules are back: "+errText(out, err))
		return
	}
	if err := l.loaded(ctx, body); err != nil {
		l.revert(ctx, file, change, perr == nil)
		rep.add(idRules, StatusFailed, "the audit rules did not load, and the previous rules are back: "+err.Error())
		return
	}
	rec.put(change)
	if backlog > 0 && backlog < backlogWanted {
		rec.put(Change{ID: idBacklog, Target: "backlog_limit", Before: strconv.Itoa(backlog), Set: strconv.Itoa(backlogWanted)})
	}
	rep.add(idRules, StatusSet, "the audit rules are loaded")
}

// revert puts the previous rules back: the file as it was (or gone), loaded
// again.
func (l *Linux) revert(ctx context.Context, file string, c Change, had bool) {
	if had {
		_ = os.WriteFile(file, []byte(c.Before), 0o640) //nolint:gosec // auditd rules are root-owned and group-readable
	} else {
		_ = os.Remove(file)
	}
	_, _ = l.run(ctx, "augenrules", "--load")
}

// loaded checks that the kernel holds as many rules of each of the file's keys
// as the file has. auditctl -l prints rules normalised, so keys and counts are
// compared, not text.
func (l *Linux) loaded(ctx context.Context, body string) error {
	out, err := l.run(ctx, "auditctl", "-l")
	if err != nil {
		return fmt.Errorf("auditctl -l: %s", errText(out, err))
	}
	have := keyCounts(out)
	want := keyCounts(body)
	for k, n := range want {
		if have[k] != n {
			return fmt.Errorf("%d rules of %s are loaded, the file has %d", have[k], k, n)
		}
	}
	return nil
}

// Undo puts back what Apply changed, where the computer still has what was
// set; anything changed since is left and reported. The persistent journal
// stays.
func (l *Linux) Undo(ctx context.Context) Report {
	var rep Report
	rec := l.Store.Load()
	had := rec.find(idRules) != nil
	if c := rec.find(idRules); c != nil {
		l.undoRules(ctx, &rep, &rec, c)
	}
	if c := rec.find(idBacklog); c != nil {
		l.undoBacklog(ctx, &rep, &rec, c)
	}
	if c := rec.find(idJournal); c != nil {
		rep.add(idJournal, StatusLeft, "the journal stays on disk: removing it would delete the logs kept since")
		rec.drop(idJournal)
	}
	// Whichever EasyRMM feature installed auditd, the last one out removes
	// it (ADR-0060, "auditd itself, last one out").
	if rec.find(idAuditdPackage) != nil || had {
		l.undoAuditd(ctx, &rep, &rec)
	}
	if err := l.Store.Save(rec); err != nil {
		rep.add("record", StatusFailed, err.Error())
	}
	return rep
}

func (l *Linux) undoRules(ctx context.Context, rep *Report, rec *Record, c *Change) {
	file := l.path(c.Target)
	cur, err := os.ReadFile(file) //nolint:gosec // a path the settings name inside the configuration folder
	switch {
	case errors.Is(err, os.ErrNotExist):
		rec.drop(idRules)
		rep.add(idRules, StatusRemoved, "the rules file was already gone")
	case err != nil:
		rep.add(idRules, StatusFailed, err.Error())
	case hash(string(cur)) != c.Set:
		rec.drop(idRules)
		rep.add(idRules, StatusLeft, "the rules file was changed since: left as it is")
	default:
		if c.Absent {
			err = os.Remove(file)
		} else {
			err = os.WriteFile(file, []byte(c.Before), 0o640) //nolint:gosec // a configuration file put back as it was
		}
		if err != nil {
			rep.add(idRules, StatusFailed, err.Error())
			return
		}
		rec.drop(idRules)
		if out, err := l.run(ctx, "augenrules", "--load"); err != nil {
			rep.add(idRules, StatusRemoved, "the file is removed; the rules unload at the next restart ("+errText(out, err)+")")
			return
		}
		rep.add(idRules, StatusRemoved, "the audit rules are removed")
	}
}

func (l *Linux) undoBacklog(ctx context.Context, rep *Report, rec *Record, c *Change) {
	out, _ := l.run(ctx, "auditctl", "-s")
	if m := backlogRE.FindStringSubmatch(out); m == nil || m[1] != c.Set {
		rep.add(idBacklog, StatusLeft, "the backlog limit was changed since: left as it is")
	} else if o, err := l.run(ctx, "auditctl", "-b", c.Before); err != nil {
		rep.add(idBacklog, StatusFailed, errText(o, err))
		return
	} else {
		rep.add(idBacklog, StatusRemoved, "the backlog limit is back to "+c.Before)
	}
	rec.drop(idBacklog)
}

// undoAuditd removes auditd if this feature installed it and it is the last
// one out: no EasyRMM rules file is left, every file left in rules.d is the
// package's own and unchanged, and removing it removes nothing else.
func (l *Linux) undoAuditd(ctx context.Context, rep *Report, rec *Record) {
	keep := func(why string) {
		rep.add("auditd", StatusLeft, why)
		rec.drop(idAuditdPackage)
	}
	if !l.exists(AuditdMarker) {
		if rec.find(idAuditdPackage) != nil {
			keep("auditd stays: the marker of EasyRMM's install is gone")
		}
		return
	}
	pkgs, ok := l.markerPackages()
	if !ok {
		keep("auditd stays: " + AuditdMarker + " names its packages in a form not known here")
		return
	}
	if l.Root == "" && !markerDirOK(ctx, l) {
		keep("auditd stays: " + filepath.Dir(AuditdMarker) + " is not a directory, not a link, that root owns and root alone may write, so " + AuditdMarker + " is not read")
		return
	}
	es, _ := os.ReadDir(l.path(rulesDir))
	deb := l.has("dpkg")
	for _, e := range es {
		if strings.Contains(e.Name(), "-easyrmm-") {
			keep("auditd stays: another EasyRMM feature still has rules in " + rulesDir)
			return
		}
		full := filepath.Join(rulesDir, e.Name())
		var err error
		if deb {
			_, err = l.run(ctx, "dpkg", "-S", full)
		} else {
			_, err = l.run(ctx, "rpm", "-qf", full)
		}
		if err != nil {
			keep("auditd stays: " + full + " is not the package's own")
			return
		}
	}
	var out string
	var err error
	if deb {
		out, err = l.run(ctx, "dpkg", "--verify", "auditd")
	} else {
		out, err = l.run(ctx, "rpm", "-V", "audit")
	}
	if err != nil || trim(out) != "" {
		keep("auditd stays: its files were changed")
		return
	}
	var remove []string
	if deb {
		sim, serr := l.run(ctx, "apt-get", append([]string{"-s", "remove"}, pkgs...)...)
		if serr != nil || otherRemovals(sim, pkgs) {
			keep("auditd stays: removing it would remove other packages")
			return
		}
		remove = append([]string{"env", "DEBIAN_FRONTEND=noninteractive", "apt-get", "remove", "-y"}, pkgs...)
	} else {
		if _, terr := l.run(ctx, "rpm", append([]string{"-e", "--test"}, pkgs...)...); terr != nil {
			keep("auditd stays: removing it would remove other packages")
			return
		}
		remove = append([]string{"rpm", "-e"}, pkgs...)
	}
	_, _ = l.run(ctx, "systemctl", "stop", "auditd")
	if o, err := l.run(ctx, remove[0], remove[1:]...); err != nil {
		rep.add("auditd", StatusFailed, "removing auditd failed: "+errText(o, err))
		return
	}
	_ = os.Remove(l.path(AuditdMarker))
	rec.drop(idAuditdPackage)
	rep.add("auditd", StatusRemoved, "auditd, which EasyRMM installed, is removed")
}

// otherRemovals reports whether apt's simulation removes any package but auditd.
func otherRemovals(sim string, pkgs []string) bool {
	for _, line := range strings.Split(sim, "\n") {
		if rest, ok := strings.CutPrefix(line, "Remv "); ok {
			if f := strings.Fields(rest); len(f) > 0 && !slices.Contains(pkgs, f[0]) {
				return true
			}
		}
	}
	return false
}
