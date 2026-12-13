package ntpfleet

import (
	"os"
	"os/exec"
	"path/filepath"
	"reflect"
	"strings"
	"testing"
)

// box is a computer for the Linux script: a root folder, and stand-ins for systemctl, timedatectl and chronyc that read
// their answers from environment variables and keep what they are told in files under the root.
type box struct {
	t    *testing.T
	root string
	bin  string
	env  []string
}

const systemctlStub = `#!/bin/sh
case "$1" in
is-active) shift; [ "$1" = "--quiet" ] && shift; for a in $FAKE_ACTIVE; do [ "$a" = "$1" ] && exit 0; done; exit 3 ;;
restart) echo "$@" >> "$EASYRMM_NTP_ROOT/restarts"; exit "${FAKE_RESTART_RC:-0}" ;;
esac
exit 0
`

const timedatectlStub = `#!/bin/sh
case "$1 $2 $3" in
"show -p Timezone") cat "$EASYRMM_NTP_ROOT/tz" 2>/dev/null ;;
"show -p NTPSynchronized") echo "${FAKE_SYNCED:-yes}" ;;
"show -p NTP") echo "${FAKE_NTP:-yes}" ;;
esac
case "$1" in
set-timezone) echo "$2" > "$EASYRMM_NTP_ROOT/tz" ;;
set-ntp) echo "$2" > "$EASYRMM_NTP_ROOT/setntp" ;;
timesync-status) printf '       Server: 10.0.0.9 (ntp.example)\n Poll interval: 32s\n       Stratum: 2\n        Offset: -1.250ms\n' ;;
esac
exit 0
`

const chronycStub = `#!/bin/sh
case "$1" in
tracking) printf 'Reference ID    : C0A80001 (ntp.example)\nStratum         : 3\nSystem time     : 0.000100000 seconds slow of NTP time\nLeap status     : Normal\n' ;;
reload) exit "${FAKE_RELOAD_RC:-0}" ;;
esac
exit 0
`

func newBox(t *testing.T, active string) *box {
	t.Helper()
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	b := &box{t: t, root: t.TempDir(), bin: t.TempDir()}
	for name, body := range map[string]string{"systemctl": systemctlStub, "timedatectl": timedatectlStub, "chronyc": chronycStub} {
		if err := os.WriteFile(filepath.Join(b.bin, name), []byte(body), 0o755); err != nil { //nolint:gosec // a test's stand-in command
			t.Fatal(err)
		}
	}
	b.file("tz", "UTC\n")
	b.file("usr/share/zoneinfo/Europe/Berlin", "x")
	b.file("usr/share/zoneinfo/UTC", "x")
	b.env = []string{"PATH=" + b.bin + ":/usr/bin:/bin", "EASYRMM_NTP_ROOT=" + b.root, "FAKE_ACTIVE=" + active}
	return b
}

func (b *box) file(rel, content string) {
	b.t.Helper()
	p := filepath.Join(b.root, rel)
	if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
		b.t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o600); err != nil {
		b.t.Fatal(err)
	}
}

func (b *box) read(rel string) string {
	b.t.Helper()
	d, err := os.ReadFile(filepath.Join(b.root, rel))
	if err != nil {
		return ""
	}
	return string(d)
}

func (b *box) chronyDirs() {
	b.file("etc/chrony/chrony.conf", "pool 2.debian.pool.ntp.org iburst\nsourcedir /etc/chrony/sources.d\n")
	if err := os.MkdirAll(filepath.Join(b.root, "etc/chrony/sources.d"), 0o750); err != nil {
		b.t.Fatal(err)
	}
}

func (b *box) run(extraEnv []string, args ...string) *LinuxStatus {
	b.t.Helper()
	script := filepath.Join(b.t.TempDir(), "linuxntp.sh")
	if err := os.WriteFile(script, []byte(linuxScript), 0o600); err != nil {
		b.t.Fatal(err)
	}
	cmd := exec.Command("bash", append([]string{script}, args...)...) //nolint:gosec // the script under test
	cmd.Env = append(append([]string{}, b.env...), extraEnv...)
	out, err := cmd.CombinedOutput()
	if err != nil {
		b.t.Fatalf("the script failed: %v\n%s", err, out)
	}
	st, err := parseResult(string(out))
	if err != nil {
		b.t.Fatalf("no result: %v\n%s", err, out)
	}
	return st
}

func TestScriptStatusChrony(t *testing.T) {
	b := newBox(t, "chronyd")
	b.chronyDirs()
	b.file("etc/chrony/sources.d/easyrmm.sources", "# Written by EasyRMM.\nserver a.example iburst prefer\nserver b.example iburst prefer\n")
	st := b.run(nil, "status")
	if !st.OK || st.Daemon != "chrony" || st.Timezone != "UTC" || st.Source != "ntp.example" || st.Stratum == nil || *st.Stratum != 3 ||
		st.OffsetMs == nil || *st.OffsetMs != -0.1 || st.Synchronized == nil || !*st.Synchronized ||
		!reflect.DeepEqual(st.Managed, []string{"a.example", "b.example"}) || st.SystemUTC == "" {
		t.Fatalf("%+v", st)
	}
}

func TestScriptStatusTimesyncd(t *testing.T) {
	b := newBox(t, "systemd-timesyncd")
	st := b.run([]string{"FAKE_SYNCED=no"}, "status")
	if st.Daemon != "timesyncd" || st.Source != "10.0.0.9" || st.OffsetMs == nil || *st.OffsetMs != -1.25 ||
		st.Synchronized == nil || *st.Synchronized || len(st.Managed) != 0 {
		t.Fatalf("%+v", st)
	}
	if st := newBox(t, "").run(nil, "status"); st.Daemon != "none" || !st.OK {
		t.Errorf("no service: %+v", st)
	}
}

func TestScriptApplyChrony(t *testing.T) {
	b := newBox(t, "chronyd")
	b.chronyDirs()
	st := b.run(nil, "apply", "a.example b.example", "Europe/Berlin")
	if !st.OK || !reflect.DeepEqual(st.Changed, []string{"timezone", "servers"}) || st.Timezone != "Europe/Berlin" || !reflect.DeepEqual(st.Managed, []string{"a.example", "b.example"}) {
		t.Fatalf("%+v", st)
	}
	f := b.read("etc/chrony/sources.d/easyrmm.sources")
	if !strings.Contains(f, "server a.example iburst prefer\n") || !strings.Contains(f, "Written by EasyRMM") {
		t.Errorf("file: %q", f)
	}
	if !strings.Contains(b.read("etc/chrony/chrony.conf"), "pool 2.debian.pool.ntp.org") {
		t.Error("the distribution's own configuration was changed")
	}
	// Again: nothing changes.
	if again := b.run(nil, "apply", "b.example a.example", "Europe/Berlin"); !again.OK || len(again.Changed) != 0 {
		t.Errorf("second run: %+v", again)
	}
}

func TestScriptApplyChronyReloadFails(t *testing.T) {
	b := newBox(t, "chronyd")
	b.chronyDirs()
	b.file("etc/chrony/sources.d/easyrmm.sources", "server old.example iburst prefer\n")
	st := b.run([]string{"FAKE_RELOAD_RC=1", "FAKE_RESTART_RC=1"}, "apply", "new.example", "")
	if st.OK || st.Code != "command_failed" || !reflect.DeepEqual(st.Managed, []string{"old.example"}) {
		t.Fatalf("%+v", st)
	}
	// With nothing before, a failure leaves nothing behind.
	b2 := newBox(t, "chronyd")
	b2.chronyDirs()
	if st := b2.run([]string{"FAKE_RELOAD_RC=1", "FAKE_RESTART_RC=1"}, "apply", "new.example", ""); st.OK || b2.read("etc/chrony/sources.d/easyrmm.sources") != "" {
		t.Errorf("left a file: %+v", st)
	}
}

func TestScriptApplyChronyWithoutDropIn(t *testing.T) {
	b := newBox(t, "chronyd")
	b.file("etc/chrony.conf", "pool pool.ntp.org iburst\n")
	st := b.run(nil, "apply", "a.example", "")
	if st.OK || st.Code != "unsupported_time_service" {
		t.Fatalf("%+v", st)
	}
	// Red Hat's folder is used when it is there.
	b.file("etc/chrony.d/keep", "")
	if st := b.run(nil, "apply", "a.example", ""); !st.OK || !strings.Contains(b.read("etc/chrony.d/easyrmm.conf"), "server a.example") {
		t.Errorf("%+v", st)
	}
}

func TestScriptApplyTimesyncd(t *testing.T) {
	b := newBox(t, "systemd-timesyncd")
	st := b.run(nil, "apply", "a.example b.example", "")
	if !st.OK || !reflect.DeepEqual(st.Changed, []string{"servers"}) || !reflect.DeepEqual(st.Managed, []string{"a.example", "b.example"}) {
		t.Fatalf("%+v", st)
	}
	if f := b.read("etc/systemd/timesyncd.conf.d/easyrmm.conf"); !strings.Contains(f, "[Time]\nNTP=a.example b.example\n") {
		t.Errorf("file: %q", f)
	}
	if !strings.Contains(b.read("restarts"), "systemd-timesyncd") || strings.TrimSpace(b.read("setntp")) != "true" {
		t.Errorf("restarts %q, set-ntp %q", b.read("restarts"), b.read("setntp"))
	}
	// A restart that fails puts the old file back.
	b.file("etc/systemd/timesyncd.conf.d/easyrmm.conf", "[Time]\nNTP=old.example\n")
	if st := b.run([]string{"FAKE_RESTART_RC=1"}, "apply", "new.example", ""); st.OK || st.Code != "command_failed" || !reflect.DeepEqual(st.Managed, []string{"old.example"}) {
		t.Errorf("failed restart: %+v", st)
	}
}

func TestScriptRefusals(t *testing.T) {
	b := newBox(t, "ntpd")
	for _, c := range []struct {
		name string
		args []string
		code string
	}{
		{"ntpd is not set", []string{"apply", "a.example", ""}, "unsupported_time_service"},
		{"bad server", []string{"apply", "a;reboot", ""}, "invalid_server"},
		{"quote in a server", []string{"apply", `a"b`, ""}, "invalid_server"},
		{"too many", []string{"apply", "a b c d e f g h i", ""}, "invalid_server"},
		{"bad zone", []string{"apply", "", "../../etc/passwd"}, "invalid_timezone"},
		{"unknown zone", []string{"apply", "", "Mars/Olympus"}, "invalid_timezone"},
		{"nothing", []string{"apply", "", ""}, "nothing_to_do"},
		{"unknown action", []string{"explode"}, "unknown_action"},
	} {
		if st := b.run(nil, c.args...); st.OK || st.Code != c.code || st.Error == "" {
			t.Errorf("%s: %+v", c.name, st)
		}
	}
	if b.read("tz") != "UTC\n" {
		t.Error("a refused run changed the time zone")
	}
	// A time zone alone works on a computer whose time service EasyRMM does not set.
	if st := b.run(nil, "apply", "", "Europe/Berlin"); !st.OK || st.Timezone != "Europe/Berlin" {
		t.Errorf("zone only: %+v", st)
	}
}
