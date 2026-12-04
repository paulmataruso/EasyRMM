package diskselftest

import (
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The script is run with a stand-in smartctl that records its arguments and
// exits with a status the test chooses, and a folder of plain files for /dev.

// nvmeCli puts a stand-in nvme (nvme-cli) beside the stand-in smartctl, and
// nvmeExit is its exit status. They are package variables so the other tests
// keep their signature.
var (
	nvmeCli  bool
	nvmeExit int
)

type run struct {
	out   string
	code  int
	calls string
}

func runScript(t *testing.T, smartctl bool, smartctlExit int, args ...string) run {
	t.Helper()
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("bash is not installed")
	}
	dir := t.TempDir()
	bin := filepath.Join(dir, "bin")
	dev := filepath.Join(dir, "dev")
	for _, d := range []string{bin, dev} {
		if err := os.Mkdir(d, 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if err := os.WriteFile(filepath.Join(dev, "sda"), nil, 0o644); err != nil {
		t.Fatal(err)
	}
	calls := filepath.Join(dir, "calls")
	if smartctl {
		stub := "#!/bin/sh\necho \"$@\" >> '" + calls + "'\necho smartctl output\nexit " + string(rune('0'+smartctlExit)) + "\n"
		if err := os.WriteFile(filepath.Join(bin, "smartctl"), []byte(stub), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	if nvmeCli {
		stub := "#!/bin/sh\necho \"nvme $@\" >> '" + calls + "'\necho nvme output\nexit " + string(rune('0'+nvmeExit)) + "\n"
		if err := os.WriteFile(filepath.Join(bin, "nvme"), []byte(stub), 0o755); err != nil {
			t.Fatal(err)
		}
	}
	script := filepath.Join(dir, "selftest.sh")
	if err := os.WriteFile(script, []byte(scriptText()), 0o755); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command("bash", append([]string{script}, args...)...)
	cmd.Env = []string{"EASYRMM_ST_PATH=" + bin + ":/usr/bin:/bin", "EASYRMM_ST_DEVDIR=" + dev}
	out, err := cmd.CombinedOutput()
	code := 0
	if ee := (*exec.ExitError)(nil); errors.As(err, &ee) {
		code = ee.ExitCode()
	} else if err != nil {
		t.Fatal(err)
	}
	got, _ := os.ReadFile(calls)
	return run{out: string(out), code: code, calls: strings.TrimSpace(strings.ReplaceAll(string(got), dev, "DEV"))}
}

func scriptText() string { return script }

func TestScriptStartsEachAction(t *testing.T) {
	for _, c := range []struct{ action, want string }{
		{"short", "-t short DEV/sda"},
		{"extended", "-t long DEV/sda"},
		{"log", "-l selftest DEV/sda"},
	} {
		r := runScript(t, true, 0, c.action, "sda")
		if r.code != 0 || r.calls != c.want || !strings.Contains(r.out, "smartctl output") {
			t.Errorf("%s: %+v", c.action, r)
		}
	}
}

func TestScriptRefusesWhatIsNotADisk(t *testing.T) {
	for _, disk := range []string{"", "../etc/passwd", "sda;ls", "-x", "sda1", "/dev/sda", "nvme0", "sda sdb", "SDA", "$(id)"} {
		r := runScript(t, true, 0, "short", disk)
		if r.code != 2 || r.calls != "" {
			t.Errorf("disk %q: %+v", disk, r)
		}
	}
	for _, action := range []string{"", "abort", "-t", "short; ls", "enable"} {
		r := runScript(t, true, 0, action, "sda")
		if r.code != 2 || r.calls != "" {
			t.Errorf("action %q: %+v", action, r)
		}
	}
}

func TestScriptNamesTheDisksTheServerAddresses(t *testing.T) {
	for _, disk := range []string{"sda", "sdab", "vdb", "xvda", "hda", "nvme0n1", "nvme12n10", "mmcblk0"} {
		if !diskName.MatchString(disk) {
			t.Errorf("the server refuses %s", disk)
		}
		// The script's own check agrees: it gets as far as looking for the disk's file.
		if r := runScript(t, true, 0, "log", disk); strings.Contains(r.out, "not the name of a disk") {
			t.Errorf("the script refuses %s: %s", disk, r.out)
		}
	}
	for _, disk := range []string{"sda1", "nvme0", "nvme0n1p1", "loop0", "dm-0", "sr0", "md0", "../sda"} {
		if diskName.MatchString(disk) {
			t.Errorf("the server accepts %s", disk)
		}
	}
}

func TestScriptSaysWhenSmartctlIsMissing(t *testing.T) {
	r := runScript(t, false, 0, "short", "sda")
	if r.code != 3 || !strings.Contains(r.out, "smartctl is not installed") || !strings.Contains(r.out, "never installs it") {
		t.Errorf("%+v", r)
	}
}

func TestScriptSmartctlExitStatus(t *testing.T) {
	// Bits 0 and 1 are failures to run; the rest describe the drive's health, which is not this command's failure.
	if r := runScript(t, true, 2, "short", "sda"); r.code != 5 || !strings.Contains(r.out, "could not do that") {
		t.Errorf("exit 2: %+v", r)
	}
	if r := runScript(t, true, 1, "short", "sda"); r.code != 5 {
		t.Errorf("exit 1: %+v", r)
	}
	if r := runScript(t, true, 4, "log", "sda"); r.code != 0 {
		t.Errorf("exit 4 (a disk health bit): %+v", r)
	}
}

// The script never aborts a test, enables or disables SMART, or runs anything but a start or a log read.
func TestScriptOnlyStartsOrReads(t *testing.T) {
	for _, bad := range []string{" -X ", "-s on", "-s off", "-t abort", "-t offline", "eval", "rm "} {
		if strings.Contains(script, bad) {
			t.Errorf("the script contains %q", bad)
		}
	}
}

// An NVMe drive is driven by nvme-cli's Device Self-test command on the
// controller (nvme0 for nvme0n1) where it is installed, and by smartctl where
// it is not; a SATA disk is never given to nvme.
func TestScriptNVMeThroughNVMeCli(t *testing.T) {
	nvmeCli = true
	defer func() { nvmeCli, nvmeExit = false, 0 }()
	for _, c := range []struct{ action, disk, want string }{
		{"short", "nvme0n1", "nvme device-self-test DEV/nvme0 --self-test-code=1"},
		{"extended", "nvme12n10", "nvme device-self-test DEV/nvme12 --self-test-code=2"},
		{"log", "nvme0n1", "nvme self-test-log DEV/nvme0"},
	} {
		r := runScript(t, true, 0, c.action, c.disk)
		if r.code != 0 || r.calls != c.want || !strings.Contains(r.out, "nvme output") {
			t.Errorf("%s %s: %+v", c.action, c.disk, r)
		}
	}
	if r := runScript(t, true, 0, "short", "sda"); r.code != 0 || r.calls != "-t short DEV/sda" {
		t.Errorf("sata: %+v", r)
	}
	nvmeExit = 1
	if r := runScript(t, true, 0, "short", "nvme0n1"); r.code != 5 || !strings.Contains(r.out, "nvme could not do that") {
		t.Errorf("failing nvme: %+v", r)
	}
}

func TestScriptNVMeFallsBackToSmartctl(t *testing.T) {
	if r := runScript(t, true, 0, "short", "nvme0n1"); r.code != 0 || r.calls != "-t short DEV/nvme0n1" {
		t.Errorf("%+v", r)
	}
}
