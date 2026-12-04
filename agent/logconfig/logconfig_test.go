package logconfig

import (
	"context"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"runtime"
	"strings"
	"testing"
)

// fake is a computer: programs answer from its state.
type fake struct {
	calls  []string
	reg    map[string]string // "key|name" -> decimal
	audit  map[string]string // guid -> "Success and Failure" ...
	sizes  map[string]int64
	policy map[string]bool
	acl    map[string]string // channel -> access list (SDDL)
	str    map[string]string // "key|name" -> REG_SZ value
	failOn string
	// Linux
	loaded     string // what auditctl -l prints
	status     string
	container  bool
	augenFails bool
	pkgInstall bool
}

func (f *fake) run(_ context.Context, name string, args ...string) (string, error) {
	line := name + " " + strings.Join(args, " ")
	f.calls = append(f.calls, line)
	if f.failOn != "" && strings.Contains(line, f.failOn) {
		return "boom", errors.New("exit 1")
	}
	switch name {
	case "reg":
		return f.regCmd(args)
	case "auditpol":
		return f.auditCmd(args)
	case "wevtutil":
		return f.wevt(args)
	case "systemd-detect-virt":
		if f.container {
			return "docker\n", nil
		}
		return "none\n", errors.New("exit 1")
	case "auditctl":
		if args[0] == "-s" {
			return f.status, nil
		}
		if args[0] == "-l" {
			return f.loaded, nil
		}
	case "augenrules":
		if f.augenFails {
			return "bad rule", errors.New("exit 1")
		}
		b, _ := os.ReadFile(filepath.Join(f.root(), RulesFile))
		f.loaded = loadedFrom(string(b))
	}
	return "", nil
}

func (f *fake) root() string { return f.reg["root|"] }

// loadedFrom prints a rules file as auditctl -l would: one line per rule,
// keys as "-F key=".
func loadedFrom(body string) string {
	var out []string
	for _, l := range strings.Split(body, "\n") {
		if k := lineKey(l); k != "" {
			out = append(out, strings.Replace(l, "-k "+k, "-F key="+k, 1))
		}
	}
	return strings.Join(out, "\n")
}

func (f *fake) regCmd(args []string) (string, error) {
	switch args[0] {
	case "query":
		if v, ok := f.str[args[1]+"|"+args[3]]; ok {
			return fmt.Sprintf("\n%s\n    %s    REG_SZ    %s\n", args[1], args[3], v), nil
		}
		v, ok := f.reg[args[1]+"|"+args[3]]
		if !ok {
			return "", errors.New("not found")
		}
		return fmt.Sprintf("\n%s\n    %s    REG_DWORD    0x%s\n", args[1], args[3], hexOf(v)), nil
	case "add":
		if args[5] == "REG_SZ" {
			f.str[args[1]+"|"+args[3]] = args[7]
			return "", nil
		}
		f.reg[args[1]+"|"+args[3]] = args[7]
	case "delete":
		delete(f.reg, args[1]+"|"+args[3])
		delete(f.str, args[1]+"|"+args[3])
	}
	return "", nil
}

func hexOf(dec string) string { var n int; _, _ = fmt.Sscan(dec, &n); return fmt.Sprintf("%x", n) }

func (f *fake) auditCmd(args []string) (string, error) {
	guid := strings.TrimPrefix(args[1], "/subcategory:")
	if args[0] == "/get" {
		s := f.audit[guid]
		if s == "" {
			s = "No Auditing"
		}
		return "Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting\nPC,System,X," + guid + "," + s + ",\n", nil
	}
	s, fl := args[2] == "/success:enable", args[3] == "/failure:enable"
	m := map[[2]bool]string{{true, true}: "Success and Failure", {true, false}: "Success", {false, true}: "Failure", {false, false}: "No Auditing"}
	f.audit[guid] = m[[2]bool{s, fl}]
	return "", nil
}

func (f *fake) wevt(args []string) (string, error) {
	ch := args[1]
	sz, ok := f.sizes[ch]
	if _, has := f.acl[ch]; !ok && !has {
		return "", errors.New("no such log")
	}
	if args[0] == "sl" && strings.HasPrefix(args[2], "/ca:") {
		f.acl[ch] = strings.TrimPrefix(args[2], "/ca:")
		return "", nil
	}
	if args[0] == "sl" {
		var n int64
		_, _ = fmt.Sscan(strings.TrimPrefix(args[2], "/ms:"), &n)
		f.sizes[ch] = n
		return "", nil
	}
	ca := ""
	if sd, ok := f.str[classicKey+"|CustomSD"]; ok && ch == classicPowerShell {
		f.acl[ch] = sd // the classic log's list is its CustomSD
	}
	if a := f.acl[ch]; a != "" {
		ca = "channelAccess: " + a + "\n"
	}
	return fmt.Sprintf("name: %s\n%sretention: false\nmaxSize: %d\n", ch, ca, sz), nil
}

func newWin(t *testing.T, f *fake, set Settings) *Windows {
	t.Helper()
	return &Windows{Run: f.run, Store: NewStore(t.TempDir()), Settings: set,
		DomainJoined: func(context.Context) bool { return false }, DomainController: func(context.Context) bool { return false },
		FreeSystemBytes: func() (uint64, bool) { return 50 << 30, true }}
}

func newFake() *fake {
	return &fake{reg: map[string]string{}, audit: map[string]string{}, sizes: map[string]int64{
		"Security": 20 << 20, "System": 20 << 20, "Application": 100 << 20, "Microsoft-Windows-PowerShell/Operational": 1 << 20,
	}, policy: map[string]bool{}, acl: map[string]string{}, str: map[string]string{}}
}

func status(r Report, id string) string {
	for _, i := range r.Items {
		if i.ID == id {
			return i.Status
		}
	}
	return "(none)"
}

func TestWindowsRaisesOnlyAndUndoesExactly(t *testing.T) {
	f := newFake()
	logon := "{0CCE9215-69AE-11D9-BED3-505054503030}"
	f.audit[logon] = "Success" // raised to success and failure
	lock := "{0CCE9217-69AE-11D9-BED3-505054503030}"
	f.audit[lock] = "Success and Failure" // stricter than the table: left
	w := newWin(t, f, Settings{CommandLines: true})
	rep := w.Apply(context.Background())
	if status(rep, "audit.Logon") != StatusSet || f.audit[logon] != "Success and Failure" {
		t.Fatalf("logon: %v %q", status(rep, "audit.Logon"), f.audit[logon])
	}
	if status(rep, "audit.Account Lockout") != StatusInPlace || f.audit[lock] != "Success and Failure" {
		t.Fatal("a stricter value was touched")
	}
	if f.audit["{0CCE9242-69AE-11D9-BED3-505054503030}"] != "" {
		t.Error("a domain controller row was set on a member computer")
	}
	if f.sizes["Security"] != 1024000*1024 || f.sizes["Application"] != 100<<20 {
		t.Errorf("sizes %v", f.sizes)
	}
	if f.reg[`HKLM\SYSTEM\CurrentControlSet\Control\Lsa|SCENoApplyLegacyAuditPolicy`] != "1" {
		t.Error("subcategories do not override categories")
	}
	// Run again: nothing more is set, the record keeps the first values.
	again := w.Apply(context.Background())
	for _, i := range again.Items {
		if i.Status == StatusSet {
			t.Errorf("second run set %s", i.ID)
		}
	}
	// Someone changes one value since: undo leaves it.
	f.audit[logon] = "Failure"
	undo := w.Undo(context.Background())
	if status(undo, "audit.Logon") != StatusLeft || f.audit[logon] != "Failure" {
		t.Errorf("changed value: %v", status(undo, "audit.Logon"))
	}
	if f.sizes["Security"] != 20<<20 {
		t.Errorf("Security size not put back: %d", f.sizes["Security"])
	}
	if _, ok := f.reg[`HKLM\SYSTEM\CurrentControlSet\Control\Lsa|SCENoApplyLegacyAuditPolicy`]; ok {
		t.Error("a value that was absent was not removed")
	}
	if f.audit["{0CCE9210-69AE-11D9-BED3-505054503030}"] != "No Auditing" {
		t.Error("a row set from none was not put back")
	}
	if len(w.Store.Load().Changes) != 0 {
		t.Error("the record is not empty after undo")
	}
}

func TestWindowsOwnersWin(t *testing.T) {
	f := newFake()
	// A policy turned script block logging off: left, named.
	f.reg[`HKLM\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging|EnableScriptBlockLogging`] = "0"
	// Group Policy sets the Application log's size.
	f.reg[`HKLM\SOFTWARE\Policies\Microsoft\Windows\EventLog\System|MaxSize`] = "1000"
	w := newWin(t, f, Settings{})
	rep := w.Apply(context.Background())
	if status(rep, "powershell.script-blocks") != StatusManaged || f.reg[`HKLM\SOFTWARE\Policies\Microsoft\Windows\PowerShell\ScriptBlockLogging|EnableScriptBlockLogging`] != "0" {
		t.Error("an owner's value was written")
	}
	if status(rep, "log.size.System") != StatusManaged || f.sizes["System"] != 20<<20 {
		t.Error("a policy-owned log size was changed")
	}
	if status(rep, "audit.command-lines") != StatusSkipped {
		t.Error("command lines were set with the setting off")
	}
}

func TestWindowsCannotTellIsCheckOnly(t *testing.T) {
	f := newFake()
	w := newWin(t, f, Settings{})
	w.DomainJoined = func(context.Context) bool { return true }
	rep := w.Apply(context.Background())
	if status(rep, "audit.Logon") != StatusCheck || len(f.audit) != 0 {
		t.Errorf("a domain member's audit policy was written: %v", f.audit)
	}
	// Local group policy with an audit policy: managed elsewhere.
	w2 := newWin(t, newFake(), Settings{})
	w2.LocalAuditPolicy = func() bool { return true }
	if status(w2.Apply(context.Background()), "audit.policy") != StatusManaged {
		t.Error("a local audit policy is not respected")
	}
}

func TestWindowsDomainControllers(t *testing.T) {
	f := newFake()
	w := newWin(t, f, Settings{})
	w.DomainController = func(context.Context) bool { return true }
	rep := w.Apply(context.Background())
	if status(rep, "audit.policy") != StatusSkipped || len(f.audit) != 0 {
		t.Error("a domain controller's audit policy was changed without being chosen")
	}
	f2 := newFake()
	w2 := newWin(t, f2, Settings{DomainControllers: true})
	w2.DomainController = func(context.Context) bool { return true }
	w2.Apply(context.Background())
	if f2.audit["{0CCE9242-69AE-11D9-BED3-505054503030}"] != "Success and Failure" {
		t.Error("a chosen domain controller got no Kerberos auditing")
	}
}

func TestWindowsSmallDiskAndMissingLogs(t *testing.T) {
	f := newFake()
	w := newWin(t, f, Settings{})
	w.FreeSystemBytes = func() (uint64, bool) { return 5 << 30, true }
	rep := w.Apply(context.Background())
	if status(rep, "log.size.Security") != StatusCheck || f.sizes["Security"] != 20<<20 {
		t.Error("the Security log was raised on a nearly full disk")
	}
	if status(rep, "log.size.PowerShellCore/Operational") != StatusSkipped {
		t.Error("a log that does not exist was not skipped")
	}
}

func TestWindowsRetentionAndFailures(t *testing.T) {
	f := newFake()
	w := newWin(t, f, Settings{})
	f.failOn = "auditpol /set"
	rep := w.Apply(context.Background())
	if len(rep.Failed()) == 0 || status(rep, "audit.Logon") != StatusFailed {
		t.Error("a failed auditpol was not reported")
	}
	if n := len(w.Store.Load().Changes); n == 0 {
		t.Error("the other changes were not recorded")
	} else {
		for _, c := range w.Store.Load().Changes {
			if strings.HasPrefix(c.ID, "audit.") {
				t.Errorf("a failed change was recorded: %s", c.ID)
			}
		}
	}
}

func TestParsers(t *testing.T) {
	f := newFake()
	w := newWin(t, f, Settings{})
	f.reg["k|v"] = "255"
	if n, ok := w.regGet(context.Background(), "k", "v"); !ok || n != 255 {
		t.Errorf("hex value: %d %v", n, ok)
	}
	if retention("retention: true\n") != StatusCheck || retention("retention: false\n") != StatusInPlace {
		t.Error("retention")
	}
	if _, _, err := w.auditState(context.Background(), "{x}"); err != nil {
		t.Error(err)
	}
	f.audit["{y}"] = "Aucun audit"
	if _, _, err := w.auditState(context.Background(), "{y}"); err == nil {
		t.Error("a localized setting was read as English")
	}
	if describe(true, false) != "success" || describe(false, true) != "failure" || describe(false, false) != "no auditing" {
		t.Error("describe")
	}
	if flag(true) != "enable" || flag(false) != "disable" {
		t.Error("flag")
	}
}

func TestAuditTableIsWellFormed(t *testing.T) {
	seen := map[string]bool{}
	for _, s := range AuditTable {
		if seen[s.GUID] || seen[s.Name] || !strings.HasPrefix(s.GUID, "{0CCE") || (!s.Success && !s.Failure) {
			t.Errorf("row %s", s.Name)
		}
		seen[s.GUID], seen[s.Name] = true, true
	}
	if len(AuditTable) != 30 {
		t.Errorf("the table has %d rows", len(AuditTable))
	}
}

// ---- Linux ----

func newLinux(t *testing.T, f *fake) (*Linux, string) {
	t.Helper()
	root := t.TempDir()
	f.reg["root|"] = root
	for _, p := range []string{"/etc/passwd", "/etc/group", "/etc/ssh/sshd_config", "/etc/audit", "/etc/pam.d", "/etc/sudoers"} {
		mk(t, root, p)
	}
	l := &Linux{Root: root, Run: f.run, Store: NewStore(t.TempDir()),
		Look: func(n string) bool { return n == "auditctl" || (n == "apt-get" && f.pkgInstall) }}
	return l, root
}

func mk(t *testing.T, root, p string) {
	t.Helper()
	full := filepath.Join(root, p)
	if strings.HasSuffix(p, "audit") || strings.HasSuffix(p, "pam.d") {
		_ = os.MkdirAll(full, 0o755)
		return
	}
	_ = os.MkdirAll(filepath.Dir(full), 0o755)
	_ = os.WriteFile(full, nil, 0o644)
}

func TestRulesAreGeneratedForTheComputer(t *testing.T) {
	uid := 996
	r := Rules(Facts{
		Exists: func(p string) bool { return p == "/etc/passwd" || p == "/etc/ssh/sshd_config" },
		Arches: []string{"b64", "b32"}, UIDMin: 500, JobsUID: &uid,
	})
	for _, want := range []string{
		"-w /etc/passwd -p wa -k easyrmm-logs-identity", "-w /etc/ssh/sshd_config -p wa -k easyrmm-logs-ssh",
		"-F arch=b32 -S execve -F auid>=500 -F auid!=4294967295 -k easyrmm-logs-commands",
		"-F auid=996 -k easyrmm-logs-jobs", "-C uid!=euid -F euid=0 -k easyrmm-logs-privileged",
	} {
		if !strings.Contains(r, want) {
			t.Errorf("missing %q in\n%s", want, r)
		}
	}
	for _, no := range []string{"/root/.ssh", "/etc/pam.d", " -e ", "-f ", "-c ", "-i ", "auditd.conf", "unset"} {
		if strings.Contains(r, no) {
			t.Errorf("unexpected %q", no)
		}
	}
	if strings.Contains(Rules(Facts{Arches: []string{"b64"}}), "easyrmm-logs-jobs") {
		t.Error("a jobs rule without a jobs user")
	}
	if len(ArchesFor("amd64")) != 2 || ArchesFor("arm64")[0] != "b64" || ArchesFor("386")[0] != "b32" {
		t.Error("arches")
	}
}

func TestLinuxApplyAndUndo(t *testing.T) {
	f := newFake()
	f.status = "enabled 1\nbacklog_limit 320\n"
	l, root := newLinux(t, f)
	rep := l.Apply(context.Background())
	if status(rep, idRules) != StatusSet {
		t.Fatalf("%+v", rep)
	}
	body, _ := os.ReadFile(filepath.Join(root, RulesFile))
	if !strings.Contains(string(body), "-b 8192") || !strings.Contains(string(body), "easyrmm-logs-identity") {
		t.Errorf("rules file:\n%s", body)
	}
	if status(rep, idJournal) != StatusSet {
		t.Error("the journal was not made persistent")
	}
	if _, err := os.Stat(filepath.Join(root, JournalDir)); err != nil {
		t.Error(err)
	}
	// A second run changes nothing.
	if again := l.Apply(context.Background()); status(again, idRules) != StatusInPlace {
		t.Errorf("second run: %+v", again)
	}
	// Undo: the file goes, the backlog is back, the journal stays.
	f.status = "enabled 1\nbacklog_limit 8192\n"
	undo := l.Undo(context.Background())
	if _, err := os.Stat(filepath.Join(root, RulesFile)); err == nil {
		t.Error("the rules file stayed")
	}
	if status(undo, idJournal) != StatusLeft || status(undo, idBacklog) != StatusRemoved {
		t.Errorf("%+v", undo)
	}
	if _, err := os.Stat(filepath.Join(root, JournalDir)); err != nil {
		t.Error("the persistent journal was removed")
	}
	if len(l.Store.Load().Changes) != 0 {
		t.Error("record not empty")
	}
}

func TestLinuxBadRulesAreRemoved(t *testing.T) {
	f := newFake()
	f.augenFails = true
	l, root := newLinux(t, f)
	rep := l.Apply(context.Background())
	if status(rep, idRules) != StatusFailed {
		t.Fatalf("%+v", rep)
	}
	if _, err := os.Stat(filepath.Join(root, RulesFile)); err == nil {
		t.Error("a file that did not load was left")
	}
	// Rules that load short of the file's count are removed too.
	f2 := newFake()
	l2, root2 := newLinux(t, f2)
	l2.Run = func(ctx context.Context, name string, args ...string) (string, error) {
		out, err := f2.run(ctx, name, args...)
		if name == "auditctl" && args[0] == "-l" {
			return "", err // nothing loaded
		}
		return out, err
	}
	if status(l2.Apply(context.Background()), idRules) != StatusFailed {
		t.Error("short rules were accepted")
	}
	if _, err := os.Stat(filepath.Join(root2, RulesFile)); err == nil {
		t.Error("short rules file left")
	}
}

func TestLinuxImmutableAndContainer(t *testing.T) {
	f := newFake()
	f.status = "enabled 2\n"
	l, root := newLinux(t, f)
	rep := l.Apply(context.Background())
	if status(rep, idRules) != StatusSet || !strings.Contains(rep.Items[len(rep.Items)-1].Detail, "restart") {
		t.Errorf("%+v", rep)
	}
	if _, err := os.Stat(filepath.Join(root, RulesFile)); err != nil {
		t.Error("an immutable computer got no file")
	}
	for _, c := range f.calls {
		if strings.Contains(c, "augenrules") {
			t.Error("rules were loaded on an immutable computer")
		}
	}
	c := newFake()
	c.container = true
	lc, rootc := newLinux(t, c)
	if status(lc.Apply(context.Background()), "auditd") != StatusSkipped {
		t.Error("a container was configured")
	}
	if _, err := os.Stat(filepath.Join(rootc, RulesFile)); err == nil {
		t.Error("a container got audit rules")
	}
}

func TestLinuxJournalOwnersAndUndoLeavesChanged(t *testing.T) {
	f := newFake()
	l, root := newLinux(t, f)
	_ = os.MkdirAll(filepath.Join(root, "/etc/systemd"), 0o755)
	_ = os.WriteFile(filepath.Join(root, journaldConfPath), []byte("[Journal]\nStorage=volatile\n"), 0o644)
	if status(l.Apply(context.Background()), idJournal) != StatusManaged {
		t.Error("an explicit Storage= was overridden")
	}
	// The rules file edited after EasyRMM wrote it is left.
	l2, root2 := newLinux(t, newFake())
	l2.Apply(context.Background())
	_ = os.WriteFile(filepath.Join(root2, RulesFile), []byte("-w /tmp -k mine\n"), 0o640)
	if status(l2.Undo(context.Background()), idRules) != StatusLeft {
		t.Error("an edited file was removed")
	}
}

func TestLinuxInstallsAndRemovesAuditdLast(t *testing.T) {
	f := newFake()
	f.pkgInstall = true
	l, root := newLinux(t, f)
	l.Look = func(n string) bool {
		return n == "apt-get" || n == "dpkg" || n == "dpkg-query" || (n == "auditctl" && installed(f))
	}
	l.Run = func(ctx context.Context, name string, args ...string) (string, error) {
		if name == "env" && strings.Contains(strings.Join(args, " "), "install") {
			f.reg["pkg|"] = "1"
		}
		if name == "dpkg-query" && strings.Contains(args[1], "Status-Abbrev") {
			out := "ii  libc6\n"
			if installed(f) {
				out += "ii  auditd\nii  libaudit1\n"
			}
			return out, nil
		}
		if name == "dpkg-query" {
			return "1:3.0.9", nil
		}
		if name == "apt-get" && args[0] == "-s" {
			return "Remv auditd [1:3.0]\nRemv libaudit1 [1:3.0]\n", nil
		}
		return f.run(ctx, name, args...)
	}
	if status(l.Apply(context.Background()), "auditd") != StatusSet {
		t.Fatal("auditd was not installed")
	}
	marker, err := os.ReadFile(filepath.Join(root, AuditdMarker))
	if err != nil {
		t.Fatal("no marker")
	}
	// In hardening's form: comment lines, then NAME/VERSION/TIME tokens.
	if !strings.HasPrefix(string(marker), "# ") || !strings.Contains(string(marker), "\nauditd/1:3.0.9/") || !strings.Contains(string(marker), " libaudit1/1:3.0.9/") {
		t.Errorf("the marker is not in hardening's form:\n%s", marker)
	}
	if names, ok := l.markerPackages(); !ok || strings.Join(names, " ") != "auditd libaudit1" {
		t.Errorf("markerPackages: %v %v", names, ok)
	}
	undo := l.Undo(context.Background())
	if status(undo, "auditd") != StatusRemoved {
		t.Fatalf("%+v", undo)
	}
	if _, err := os.Stat(filepath.Join(root, AuditdMarker)); err == nil {
		t.Error("marker left")
	}
	// Another feature's rules keep auditd.
	f2 := newFake()
	l2, root2 := newLinux(t, f2)
	l2.Look = func(n string) bool { return n == "apt-get" || n == "dpkg" || (n == "auditctl" && installed(f2)) }
	l2.Run = func(ctx context.Context, name string, args ...string) (string, error) {
		if name == "env" && strings.Contains(strings.Join(args, " "), "install") {
			f2.reg["pkg|"] = "1"
		}
		return f2.run(ctx, name, args...)
	}
	l2.Apply(context.Background())
	_ = os.WriteFile(filepath.Join(root2, rulesDir, "60-easyrmm-hardening.rules"), nil, 0o640)
	if status(l2.Undo(context.Background()), "auditd") != StatusLeft {
		t.Error("auditd was removed while hardening's rules remain")
	}
	if !otherRemovals("Remv auditd\nRemv libfoo\n", []string{"auditd"}) || otherRemovals("Inst x\nRemv auditd [1]\nRemv auditd-plugins [1]\n", []string{"auditd", "auditd-plugins"}) {
		t.Error("otherRemovals")
	}
}

func installed(f *fake) bool { return f.reg["pkg|"] == "1" }

func TestStoreAndHelpers(t *testing.T) {
	s := NewStore(t.TempDir())
	if len(s.Load().Changes) != 0 {
		t.Error("missing file")
	}
	r := Record{}
	r.put(Change{ID: "a", Before: "1", Set: "2"})
	r.put(Change{ID: "a", Before: "2", Set: "3"})
	if c := r.find("a"); c.Before != "1" || c.Set != "3" {
		t.Errorf("the first before must stay: %+v", c)
	}
	if err := s.Save(r); err != nil || len(s.Load().Changes) != 1 {
		t.Fatal(err)
	}
	r.drop("a")
	if err := s.Save(r); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(s.Path); err == nil {
		t.Error("an empty record's file was kept")
	}
	_ = os.WriteFile(s.Path, []byte("{bad"), 0o600)
	if len(s.Load().Changes) != 0 {
		t.Error("damaged record")
	}
	if firstLine("a\nb") != "a" || errText("", errors.New("x")) != "x" || errText("why\nmore", nil) != "why" {
		t.Error("text helpers")
	}
	if _, ok := systemFreeBytes(); runtime.GOOS != "windows" && ok {
		t.Error("systemFreeBytes")
	}
	if (&Linux{}).uidMin() != defaultUIDMin {
		t.Error("uid min default")
	}
}
