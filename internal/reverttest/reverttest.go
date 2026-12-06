// Package reverttest runs the keep-or-revert library (internal/linuxrevert)
// in a temporary root, against stand-ins for systemctl, nft, iptables, ufw,
// firewall-cmd, sshd, semanage and restorecon. The stand-ins keep their state
// in files, so a test can read what a revert did and what it left alone.
package reverttest

import (
	"bytes"
	"context"
	"embed"
	"errors"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/linuxrevert"
)

//go:embed fakes/*
var fakes embed.FS

// Env is one temporary root: the change folder, the unit folder and the
// stand-ins on PATH.
type Env struct {
	t *testing.T
	// Root holds everything; tests put the files a change touches in Files.
	Root  string
	Files string
	Bin   string
	// State is where the stand-ins keep what they were told.
	State string
	Base  string
	Units string
	Stamp string
	Sysd  string
	// SSHDConfig is the file the sshd stand-in reads its ports from.
	SSHDConfig string
	// Extra environment, "NAME=value".
	Extra []string
	// Deny holds stubs that fail for every firewall tool that has no stand-in, so a test can never run the real
	// iptables, nft or ufw on the machine that runs the tests. UseRealTools lifts it for a proven private namespace.
	Deny string
	real bool
}

// denied are the firewall tools a test must not run for real against the host.
var denied = []string{"nft", "ufw", "firewall-cmd", "iptables", "ip6tables", "iptables-save", "ip6tables-save", "iptables-restore",
	"ip6tables-restore", "iptables-legacy", "ip6tables-legacy", "iptables-legacy-save", "ip6tables-legacy-save", "iptables-legacy-restore",
	"ip6tables-legacy-restore", "iptables-nft", "ip6tables-nft", "iptables-nft-save", "ip6tables-nft-save", "iptables-nft-restore", "ip6tables-nft-restore"}

// netnsOf is the network namespace a command runs in ("net:[4026531840]"), run with the prefix (for example
// "ip", "netns", "exec", "lab"); no prefix is this process.
func netnsOf(t testing.TB, prefix ...string) string {
	t.Helper()
	args := append(append([]string{}, prefix...), "readlink", "/proc/self/ns/net")
	out, err := exec.CommandContext(context.Background(), args[0], args[1:]...).Output() //nolint:gosec // the test's own command
	if err != nil {
		t.Fatalf("reverttest: cannot read the network namespace (%v): %v", prefix, err)
	}
	return strings.TrimSpace(string(out))
}

// AssertPrivateNetns fails the test at once unless the commands run with the prefix are in a network namespace
// other than the host's own (init's, /proc/1/ns/net).
func AssertPrivateNetns(t testing.TB, prefix ...string) {
	t.Helper()
	host, err := os.Readlink("/proc/1/ns/net")
	if err != nil {
		t.Fatalf("reverttest: cannot read the host's network namespace: %v", err)
	}
	if got := netnsOf(t, prefix...); got == host {
		t.Fatalf("reverttest: %v would run in the host's own network namespace (%s): refusing to run firewall tools there", prefix, host)
	}
}

// UseRealTools lets scripts run the real firewall tools, after proving that the commands run with the prefix
// are in a private network namespace.
func (e *Env) UseRealTools(prefix ...string) {
	e.t.Helper()
	AssertPrivateNetns(e.t, prefix...)
	e.real = true
}

// New makes the root and installs the stand-ins.
func New(t *testing.T) *Env {
	t.Helper()
	root := t.TempDir()
	e := &Env{
		t: t, Root: root,
		Files: filepath.Join(root, "files"), Bin: filepath.Join(root, "bin"), State: filepath.Join(root, "state"),
		Base: filepath.Join(root, "change"), Units: filepath.Join(root, "units"), Stamp: filepath.Join(root, "stamps"),
		Sysd: filepath.Join(root, "run-systemd"), SSHDConfig: filepath.Join(root, "files", "sshd_config"),
	}
	e.Deny = filepath.Join(root, "deny")
	for _, d := range []string{e.Files, e.Bin, e.State, e.Units, e.Stamp, e.Sysd, e.Deny} {
		if err := os.MkdirAll(d, 0o750); err != nil {
			t.Fatal(err)
		}
	}
	for _, n := range denied {
		stub := "#!/bin/sh\necho \"reverttest: the real " + n + " was run in a test without a stand-in or a private namespace\" >&2\nexit 99\n"
		if err := os.WriteFile(filepath.Join(e.Deny, n), []byte(stub), 0o755); err != nil { //nolint:gosec // a test stub
			t.Fatal(err)
		}
	}
	entries, err := fakes.ReadDir("fakes")
	if err != nil {
		t.Fatal(err)
	}
	for _, ent := range entries {
		data, err := fakes.ReadFile("fakes/" + ent.Name())
		if err != nil {
			t.Fatal(err)
		}
		names := []string{ent.Name()}
		if ent.Name() == "iptables" {
			names = append(names, "ip6tables", "iptables-save", "ip6tables-save", "iptables-restore", "ip6tables-restore")
		}
		for _, n := range names {
			if err := os.WriteFile(filepath.Join(e.Bin, n), data, 0o755); err != nil { //nolint:gosec // a test stand-in
				t.Fatal(err)
			}
		}
	}
	return e
}

// Environ is the environment scripts run in.
func (e *Env) Environ() []string {
	path := e.Bin + ":" + os.Getenv("PATH")
	if !e.real {
		path = e.Bin + ":" + e.Deny + ":" + os.Getenv("PATH")
	}
	env := []string{
		"PATH=" + path,
		"RV_BASE=" + e.Base, "RV_UNITDIR=" + e.Units, "RV_STAMPDIR=" + e.Stamp, "RV_SYSD=" + e.Sysd,
		"RT_STATE=" + e.State, "RT_SSHD_CONFIG=" + e.SSHDConfig,
		"HOME=" + e.Root, "LC_ALL=C", "RV_BANNER_WAIT=1",
	}
	return append(env, e.Extra...)
}

// Shell is the sh that runs scripts: dash when it is there, as on Debian.
func Shell() string {
	if p, err := exec.LookPath("dash"); err == nil {
		return p
	}
	return "/bin/sh"
}

// Run runs body under the library (linuxrevert.Script) and returns its output
// and exit code.
func (e *Env) Run(body string) (string, int) {
	e.t.Helper()
	return e.RunWith(Shell(), body)
}

// RunWith is Run with a named shell.
func (e *Env) RunWith(shell, body string) (string, int) {
	e.t.Helper()
	cmd := exec.CommandContext(context.Background(), shell, "-c", linuxrevert.Script(body)) //nolint:gosec // G204: a test runs its own shell
	cmd.Env = e.Environ()
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	err := cmd.Run()
	code := 0
	if err != nil {
		var ee *exec.ExitError
		if !errors.As(err, &ee) {
			e.t.Fatalf("running %s: %v", shell, err)
		}
		code = ee.ExitCode()
	}
	return out.String(), code
}

// Start runs body in the background and returns a function that waits for it.
func (e *Env) Start(body string) func() (string, int) {
	e.t.Helper()
	cmd := exec.CommandContext(context.Background(), Shell(), "-c", linuxrevert.Script(body)) //nolint:gosec // G204: a test runs its own shell
	cmd.Env = e.Environ()
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	if err := cmd.Start(); err != nil {
		e.t.Fatal(err)
	}
	return func() (string, int) {
		err := cmd.Wait()
		code := 0
		if err != nil {
			var ee *exec.ExitError
			if !errors.As(err, &ee) {
				e.t.Fatal(err)
			}
			code = ee.ExitCode()
		}
		return out.String(), code
	}
}

// Fire runs restore.sh as the timer's service does, for the change opID.
func (e *Env) Fire(opID string) (string, int) {
	e.t.Helper()
	cmd := exec.CommandContext(context.Background(), Shell(), filepath.Join(e.Base, opID, "restore.sh")) //nolint:gosec // G204: a test runs its own shell
	cmd.Env = e.Environ()
	var out bytes.Buffer
	cmd.Stdout, cmd.Stderr = &out, &out
	err := cmd.Run()
	code := 0
	if err != nil {
		var ee *exec.ExitError
		if !errors.As(err, &ee) {
			e.t.Fatal(err)
		}
		code = ee.ExitCode()
	}
	return out.String(), code
}

// Write writes a file under Files (or at an absolute path) and returns its path.
func (e *Env) Write(name, content string) string {
	e.t.Helper()
	p := name
	if !filepath.IsAbs(p) {
		p = filepath.Join(e.Files, name)
	}
	if err := os.MkdirAll(filepath.Dir(p), 0o750); err != nil {
		e.t.Fatal(err)
	}
	if err := os.WriteFile(p, []byte(content), 0o644); err != nil { //nolint:gosec // a test file
		e.t.Fatal(err)
	}
	return p
}

// Read returns a file's text, or "<absent>" when there is none.
func (e *Env) Read(path string) string {
	b, err := os.ReadFile(path) //nolint:gosec // G304: a test reads its own files
	if err != nil {
		return "<absent>"
	}
	return string(b)
}

// StateFile is the text of a stand-in's state file, or "<absent>".
func (e *Env) StateFile(rel string) string { return e.Read(filepath.Join(e.State, rel)) }

// SetState writes a stand-in's state file.
func (e *Env) SetState(rel, content string) {
	e.t.Helper()
	e.Write(filepath.Join(e.State, rel), content)
}

// Calls is what the stand-ins were called with, one call a line.
func (e *Env) Calls() []string {
	return strings.Split(strings.TrimSpace(e.StateFile("calls.log")), "\n")
}

// OpState is the host's state word for a change ("" when there is none).
func (e *Env) OpState(opID string) string {
	return strings.TrimSpace(e.Read(filepath.Join(e.Base, opID, "state")))
}

// Exists reports whether a path is there.
func (e *Env) Exists(path string) bool {
	_, err := os.Stat(path)
	return err == nil
}
