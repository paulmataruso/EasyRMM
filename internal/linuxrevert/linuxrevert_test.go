package linuxrevert_test

import (
	"crypto/sha256"
	"encoding/hex"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/linuxrevert"
	"github.com/paulmataruso/easyrmm/internal/reverttest"
)

const (
	op1 = "11111111-1111-4111-8111-111111111111"
	op2 = "22222222-2222-4222-8222-222222222222"
)

// libraryPin is the digest of restore.sh for op1. It changes whenever the
// library does: update it on purpose, after reading the diff, since this text
// runs as root from a systemd timer.
const libraryPin = "7655edcd2b56d2327bc7fe3b4e618921ac6b028d63e840fad77eb84844cb83ee"

func result(t *testing.T, out string) linuxrevert.Result {
	t.Helper()
	r, ok := linuxrevert.ParseResult(out)
	if !ok {
		t.Fatalf("no RV_RESULT line in:\n%s", out)
	}
	return r
}

func mustCode(t *testing.T, out, code string) {
	t.Helper()
	if r := result(t, out); r.Code != code {
		t.Fatalf("result %q, want %q; output:\n%s", r.Code, code, out)
	}
}

// arm arms op with a file and the given kind, and checks the result.
func arm(t *testing.T, e *reverttest.Env, op, kind string, files ...string) {
	t.Helper()
	out, _ := e.Run("rv_arm " + op + " testmod 60 " + kind + " " + strings.Join(files, " "))
	mustCode(t, out, "armed")
}

func TestRestoreScriptPin(t *testing.T) {
	sum := sha256.Sum256([]byte(linuxrevert.RestoreText(op1)))
	if got := hex.EncodeToString(sum[:]); got != libraryPin {
		t.Fatalf("restore.sh digest %s, pinned %s (the library changed; update the pin after review)", got, libraryPin)
	}
	if !strings.HasSuffix(linuxrevert.RestoreText(op1), "rv_restore_main '"+op1+"' \"${1:-}\"\n") {
		t.Fatal("restore.sh does not end with the call for its change")
	}
}

func TestLibraryUnderShellcheckAndShells(t *testing.T) {
	dir := t.TempDir()
	lib := filepath.Join(dir, "revert.sh")
	if err := os.WriteFile(lib, []byte(linuxrevert.Library()), 0o600); err != nil {
		t.Fatal(err)
	}
	if p, err := exec.LookPath("shellcheck"); err == nil {
		if out, err := exec.Command(p, "-s", "sh", lib).CombinedOutput(); err != nil { //nolint:gosec // a test
			t.Errorf("shellcheck -s sh:\n%s", out)
		}
	} else {
		t.Log("shellcheck is not installed; CI runs it")
	}
	for _, sh := range []string{"dash", "bash", "busybox"} {
		p, err := exec.LookPath(sh)
		if err != nil {
			continue
		}
		args := []string{"-n", lib}
		if sh == "busybox" {
			args = []string{"sh", "-n", lib}
		}
		if out, err := exec.Command(p, args...).CombinedOutput(); err != nil { //nolint:gosec // a test
			t.Errorf("%s does not parse the library: %v\n%s", sh, err, out)
		}
	}
}

func TestArmKeep(t *testing.T) {
	e := reverttest.New(t)
	f := e.Write("conf", "old\n")
	arm(t, e, op1, "sshd", f)

	if got := e.OpState(op1); got != "armed" {
		t.Fatalf("state %q, want armed", got)
	}
	if got := strings.TrimSpace(e.Read(filepath.Join(e.Base, "current"))); got != op1 {
		t.Fatalf("current %q", got)
	}
	for _, name := range []string{"easyrmm-change-11111111.service", "easyrmm-change-11111111.timer"} {
		if !e.Exists(filepath.Join(e.Units, name)) {
			t.Errorf("%s is not written", name)
		}
	}
	timer := e.Read(filepath.Join(e.Units, "easyrmm-change-11111111.timer"))
	for _, want := range []string{"OnCalendar=", " UTC", "OnActiveSec=60", "Persistent=true", "AccuracySec=1s"} {
		if !strings.Contains(timer, want) {
			t.Errorf("timer lacks %q:\n%s", want, timer)
		}
	}
	svc := e.Read(filepath.Join(e.Units, "easyrmm-change-11111111.service"))
	if !strings.Contains(svc, "Type=oneshot") || !strings.Contains(svc, "ExecStart=/bin/sh "+e.Base+"/"+op1+"/restore.sh") ||
		!strings.Contains(svc, "After=network-pre.target nftables.service firewalld.service ufw.service ssh.service sshd.service ssh.socket") {
		t.Errorf("service:\n%s", svc)
	}
	if !e.Exists(filepath.Join(e.State, "timers", "easyrmm-change-11111111.timer")) {
		t.Error("the timer is not enabled")
	}
	if e.Read(filepath.Join(e.Base, op1, "restore.sh")) != linuxrevert.RestoreText(op1) {
		t.Error("restore.sh is not the library plus its call")
	}

	// One open change: another arm is refused, and so is the busy check.
	out, _ := e.Run("rv_arm " + op2 + " testmod 60 sshd " + f)
	mustCode(t, out, "revert_pending")
	if strings.TrimSpace(e.Read(filepath.Join(e.Base, "current"))) != op1 || e.Exists(filepath.Join(e.Base, op2)) {
		t.Error("a refused arm changed the open change")
	}
	out, code := e.Run("rv_busy")
	if code != 0 || strings.TrimSpace(out) != op1 {
		t.Errorf("rv_busy: %q, %d", out, code)
	}

	// Keep: the persist command runs while the change is kept; the runner goes.
	marker := filepath.Join(e.Root, "persisted")
	out, _ = e.Run("rv_keep " + op1 + " touch " + marker)
	mustCode(t, out, "kept")
	if !e.Exists(marker) {
		t.Error("the persist command did not run")
	}
	if got := e.OpState(op1); got != "kept" {
		t.Errorf("state %q", got)
	}
	if e.Exists(filepath.Join(e.Units, "easyrmm-change-11111111.timer")) || e.Exists(filepath.Join(e.State, "timers", "easyrmm-change-11111111.timer")) {
		t.Error("the timer is still there after keep")
	}
	if e.Exists(filepath.Join(e.Base, "current")) {
		t.Error("current is still set after keep")
	}
	if _, code := e.Run("rv_busy"); code == 0 {
		t.Error("busy after keep")
	}
	// A late keep answers kept again; a late fire does nothing.
	out, _ = e.Run("rv_keep " + op1)
	mustCode(t, out, "kept")
	e.Write("conf", "new\n")
	if _, code := e.Fire(op1); code != 0 {
		t.Errorf("a fire after keep exited %d", code)
	}
	if got := e.Read(f); got != "new\n" {
		t.Errorf("a fire after keep changed the file: %q", got)
	}
}

func TestKeepPersistFailureIsReported(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "sshd", e.Write("conf", "x"))
	out, _ := e.Run("rv_keep " + op1 + " false")
	if r := result(t, out); r.Code != "kept" || r.Detail != op1+" persist_failed" {
		t.Fatalf("%+v", r)
	}
	if got := e.OpState(op1); got != "kept" {
		t.Errorf("state %q", got)
	}
}

func TestFireRestoresFilesAndFreesTheComputer(t *testing.T) {
	e := reverttest.New(t)
	f := e.Write("conf", "old\n")
	gone := filepath.Join(e.Files, "added.conf")
	arm(t, e, op1, "sshd", f, gone)
	e.Write("conf", "new\n")
	e.Write("added.conf", "added\n")
	if err := os.Chmod(f, 0o600); err != nil {
		t.Fatal(err)
	}

	if out, code := e.Fire(op1); code != 0 {
		t.Fatalf("fire exited %d:\n%s", code, out)
	}
	if got := e.Read(f); got != "old\n" {
		t.Errorf("file %q, want old", got)
	}
	if st, err := os.Stat(f); err != nil || st.Mode().Perm() != 0o644 {
		t.Errorf("mode %v, %v; want 0644", st, err)
	}
	if e.Exists(gone) {
		t.Error("a file the change added is still there")
	}
	if got := e.OpState(op1); got != "reverted" {
		t.Errorf("state %q", got)
	}
	if e.Exists(filepath.Join(e.Base, "current")) || e.Exists(filepath.Join(e.Units, "easyrmm-change-11111111.timer")) {
		t.Error("current or the timer is left")
	}
	// Idempotent: a second fire changes nothing, and keep says so.
	e.Write("conf", "again\n")
	if _, code := e.Fire(op1); code != 0 {
		t.Errorf("second fire exited %d", code)
	}
	if got := e.Read(f); got != "again\n" {
		t.Errorf("a second fire put the file back again: %q", got)
	}
	out, _ := e.Run("rv_keep " + op1)
	mustCode(t, out, "already_reverted")
	// The computer is free for the next change.
	arm(t, e, op2, "sshd", f)
}

func TestSavedCopyTamperedRevertFails(t *testing.T) {
	e := reverttest.New(t)
	f := e.Write("conf", "old\n")
	arm(t, e, op1, "sshd", f)
	e.Write(filepath.Join(e.Base, op1, "files", "1"), "tampered\n")
	e.Write("conf", "new\n")
	if _, code := e.Fire(op1); code == 0 {
		t.Error("a revert with a bad saved copy exited 0")
	}
	if got := e.OpState(op1); got != "revert_failed" {
		t.Errorf("state %q", got)
	}
	if got := e.Read(f); got != "new\n" {
		t.Errorf("a tampered copy was put back: %q", got)
	}
	if res := e.Read(filepath.Join(e.Base, op1, "result")); !strings.HasPrefix(res, "revert_failed") || !strings.Contains(res, "digest") {
		t.Errorf("result %q", res)
	}
}

func TestKeepAndTimerAtOnce(t *testing.T) {
	for i := range 12 {
		e := reverttest.New(t)
		f := e.Write("conf", "old\n")
		arm(t, e, op1, "sshd", f)
		e.Write("conf", "new\n")
		var wg sync.WaitGroup
		var keepOut, fireOut string
		wg.Add(2)
		go func() { defer wg.Done(); keepOut, _ = e.Run("rv_keep " + op1) }()
		go func() { defer wg.Done(); fireOut, _ = e.Fire(op1); _ = fireOut }()
		wg.Wait()
		state := e.OpState(op1)
		switch state {
		case "kept":
			mustCode(t, keepOut, "kept")
			if got := e.Read(f); got != "new\n" {
				t.Fatalf("run %d: kept, but the file is %q", i, got)
			}
		case "reverted":
			mustCode(t, keepOut, "already_reverted")
			if got := e.Read(f); got != "old\n" {
				t.Fatalf("run %d: reverted, but the file is %q", i, got)
			}
		default:
			t.Fatalf("run %d: state %q", i, state)
		}
		if e.Exists(filepath.Join(e.Base, "current")) {
			t.Fatalf("run %d: current is left", i)
		}
	}
}

func TestRevertWaitsForTheLock(t *testing.T) {
	e := reverttest.New(t)
	f := e.Write("conf", "old\n")
	arm(t, e, op1, "sshd", f)
	e.Write("conf", "new\n")
	wait := e.Start("rv_lock 5; sleep 2")
	time.Sleep(500 * time.Millisecond)
	start := time.Now()
	if out, code := e.Fire(op1); code != 0 {
		t.Fatalf("fire exited %d:\n%s", code, out)
	}
	if d := time.Since(start); d < time.Second {
		t.Errorf("the revert did not wait for the lock holder (%s)", d)
	}
	wait()
	if got := e.OpState(op1); got != "reverted" {
		t.Errorf("state %q", got)
	}
}

func TestArmRefusals(t *testing.T) {
	cases := []struct {
		name, body, code string
		env              []string
	}{
		{"few arguments", "rv_arm " + op1 + " m", "bad_args", nil},
		{"bad id", "rv_arm ../etc m 60 sshd", "bad_args", nil},
		{"bad module", "rv_arm " + op1 + " 'a b' 60 sshd", "bad_args", nil},
		{"seconds low", "rv_arm " + op1 + " m 5 sshd", "bad_args", nil},
		{"seconds high", "rv_arm " + op1 + " m 99999 sshd", "bad_args", nil},
		{"seconds text", "rv_arm " + op1 + " m soon sshd", "bad_args", nil},
		{"bad kind", "rv_arm " + op1 + " m 60 other", "bad_args", nil},
		{"relative file", "rv_arm " + op1 + " m 60 sshd conf", "bad_args", nil},
		{"directory", "rv_arm " + op1 + " m 60 sshd /tmp", "bad_file", nil},
		{"container", "rv_arm " + op1 + " m 60 sshd", "container", []string{"RT_CONTAINER=1"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			e := reverttest.New(t)
			e.Extra = tc.env
			out, code := e.Run(tc.body)
			mustCode(t, out, tc.code)
			if code == 0 {
				t.Error("exit 0 for a refusal")
			}
			if e.Exists(filepath.Join(e.Base, op1)) {
				t.Error("a refused arm left a record")
			}
		})
	}
	t.Run("a symbolic link", func(t *testing.T) {
		e := reverttest.New(t)
		target := e.Write("real", "x")
		link := filepath.Join(e.Files, "link")
		if err := os.Symlink(target, link); err != nil {
			t.Fatal(err)
		}
		out, _ := e.Run("rv_arm " + op1 + " m 60 sshd " + link)
		mustCode(t, out, "bad_file")
	})
	t.Run("no systemd", func(t *testing.T) {
		e := reverttest.New(t)
		if err := os.Remove(e.Sysd); err != nil {
			t.Fatal(err)
		}
		out, _ := e.Run("rv_arm " + op1 + " m 60 sshd")
		mustCode(t, out, "revert_unavailable")
	})
}

// A timer that systemd cannot load leaves nothing behind: no record, no
// current, no units; and the next change can arm.
func TestArmFailureLeavesNothing(t *testing.T) {
	for _, fail := range []string{"enable", "daemon-reload"} {
		t.Run(fail, func(t *testing.T) {
			e := reverttest.New(t)
			f := e.Write("conf", "old\n")
			e.Extra = []string{"RT_SYSTEMCTL_FAIL=" + fail}
			out, _ := e.Run("rv_arm " + op1 + " m 60 sshd " + f)
			mustCode(t, out, "revert_unavailable")
			for _, p := range []string{filepath.Join(e.Base, op1), filepath.Join(e.Base, "current"),
				filepath.Join(e.Units, "easyrmm-change-11111111.timer"), filepath.Join(e.Units, "easyrmm-change-11111111.service")} {
				if e.Exists(p) {
					t.Errorf("%s is left", p)
				}
			}
			e.Extra = nil
			arm(t, e, op1, "sshd", f)
		})
	}
}

func TestStatusAndRevertNow(t *testing.T) {
	e := reverttest.New(t)
	f := e.Write("conf", "old\n")
	arm(t, e, op1, "sshd", f)
	out, code := e.Run("rv_status")
	if code != 0 {
		t.Fatalf("status exited %d", code)
	}
	for _, want := range []string{"state=armed", "module=testmod", "kind=sshd", "window=60", "deadlineUtc=", "remaining="} {
		if !strings.Contains(out, want) {
			t.Errorf("status lacks %q:\n%s", want, out)
		}
	}
	e.Write("conf", "new\n")
	out, _ = e.Run("rv_revert_now " + op1)
	mustCode(t, out, "reverted")
	if got := e.Read(f); got != "old\n" {
		t.Errorf("file %q", got)
	}
	out, _ = e.Run("rv_status " + op1)
	if !strings.Contains(out, "state=reverted") || !strings.Contains(out, "result=reverted") {
		t.Errorf("status after revert:\n%s", out)
	}
	out, _ = e.Run("rv_status " + op2)
	mustCode(t, out, "unknown")
	out, _ = e.Run("rv_revert_now " + op2)
	mustCode(t, out, "unknown")
	out, _ = e.Run("rv_keep " + op2)
	mustCode(t, out, "unknown")
}

func TestRevertNowOfAKeptChange(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "sshd", e.Write("conf", "x"))
	e.Run("rv_keep " + op1)
	out, _ := e.Run("rv_revert_now " + op1)
	mustCode(t, out, "already_kept")
}

func TestArmingThatNeverFinishedDoesNotBlock(t *testing.T) {
	e := reverttest.New(t)
	dir := filepath.Join(e.Base, op1)
	if err := os.MkdirAll(dir, 0o700); err != nil {
		t.Fatal(err)
	}
	e.Write(filepath.Join(dir, "state"), "arming\n")
	e.Write(filepath.Join(e.Base, "current"), op1+"\n")
	if _, code := e.Run("rv_busy"); code != 0 {
		t.Error("a change that is arming now is not busy")
	}
	old := time.Now().Add(-10 * time.Minute)
	if err := os.Chtimes(filepath.Join(dir, "state"), old, old); err != nil {
		t.Fatal(err)
	}
	if _, code := e.Run("rv_busy"); code == 0 {
		t.Error("a change stuck arming for ten minutes is still busy")
	}
}

func TestCleanRemovesOldEndedRecords(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "sshd", e.Write("conf", "x"))
	e.Run("rv_keep " + op1)
	arm(t, e, op2, "sshd", e.Write("conf", "x"))
	old := time.Now().Add(-9 * 24 * time.Hour)
	if err := os.Chtimes(filepath.Join(e.Base, op1, "state"), old, old); err != nil {
		t.Fatal(err)
	}
	if err := os.Chtimes(filepath.Join(e.Base, op2, "state"), old, old); err != nil {
		t.Fatal(err)
	}
	out, _ := e.Run("rv_clean")
	if r := result(t, out); r.Code != "cleaned" || r.Detail != "1" {
		t.Errorf("%+v", r)
	}
	if e.Exists(filepath.Join(e.Base, op1)) {
		t.Error("an old kept record is left")
	}
	if !e.Exists(filepath.Join(e.Base, op2)) {
		t.Error("an armed change was cleaned")
	}
}

func TestPutAndRecordNames(t *testing.T) {
	e := reverttest.New(t)
	arm(t, e, op1, "fw-rule", e.Write("conf", "x"))
	if _, code := e.Run("rv_put " + op1 + " ../escape x"); code == 0 {
		t.Error("rv_put took a path")
	}
	if _, code := e.Run("rv_put " + op1 + " rule.op replace && rv_record " + op1 + " fwd.add 'a'"); code != 0 {
		t.Error("rv_put and rv_record refused good names")
	}
	if _, code := e.Run("rv_put " + op2 + " rule.op x"); code == 0 {
		t.Error("rv_put wrote to a change that is not armed")
	}
}

func TestBusyIdenticalInHardening(t *testing.T) {
	data, err := os.ReadFile(filepath.FromSlash("../../server/internal/jobs/hardening/linux.sh"))
	if err != nil {
		t.Fatal(err)
	}
	fn := linuxrevert.BusyFunc()
	if !strings.HasPrefix(fn, "rv_busy() {\n") || !strings.HasSuffix(fn, "}\n") {
		t.Fatalf("BusyFunc is not the function:\n%s", fn)
	}
	if !strings.Contains(string(data), fn) {
		t.Fatal("hardening/linux.sh does not carry rv_busy byte for byte (copy BusyFunc into it)")
	}
}

func TestParseResult(t *testing.T) {
	if r, ok := linuxrevert.ParseResult("noise\nRV_RESULT armed id 123\n"); !ok || r.Code != "armed" || r.Detail != "id 123" || !r.Good() {
		t.Errorf("%+v %v", r, ok)
	}
	if r, ok := linuxrevert.ParseResult("RV_RESULT revert_pending abc\n"); !ok || r.Good() {
		t.Errorf("%+v %v", r, ok)
	}
	if _, ok := linuxrevert.ParseResult("nothing\n"); ok {
		t.Error("a result from nothing")
	}
	if linuxrevert.Dir == "" {
		t.Error("no dir")
	}
}
