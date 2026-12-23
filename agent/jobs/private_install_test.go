package jobs

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"os"
	"path/filepath"
	"runtime"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type fakeSource struct {
	body []byte
	err  error
	got  string

	breakAt int
	offsets []int64
}

// breakAt, when set, ends the first transfer after that many bytes.
func (f *fakeSource) Package(_ context.Context, id string, offset int64, w io.Writer) error {
	f.got = id
	f.offsets = append(f.offsets, offset)
	if f.err != nil {
		return f.err
	}
	rest := f.body[min(offset, int64(len(f.body))):]
	if f.breakAt > 0 && len(f.offsets) == 1 {
		if _, err := w.Write(rest[:f.breakAt]); err != nil {
			return err
		}
		return io.ErrUnexpectedEOF
	}
	_, err := w.Write(rest)
	return err
}

func init() { downloadPause = 0 }

func privParams(body []byte, kind, action string) agentproto.PrivateInstallParams {
	sum := sha256.Sum256(body)
	return agentproto.PrivateInstallParams{Action: action, PackageID: uuid.NewString(), Name: "acme-agent", InstallerType: kind,
		SHA256: hex.EncodeToString(sum[:]), Size: int64(len(body))}
}

func TestParsePrivateParams(t *testing.T) {
	ok := privParams([]byte("x"), agentproto.PackageDEB, "install")
	enc := func(p agentproto.PrivateInstallParams) []byte { b, _ := json.Marshal(p); return b }
	mut := func(f func(*agentproto.PrivateInstallParams)) agentproto.PrivateInstallParams {
		p := ok
		f(&p)
		return p
	}
	cases := []struct {
		name string
		raw  []byte
		goos string
		bad  bool
	}{
		{"fine", enc(ok), "linux", false},
		{"not json", []byte("{"), "linux", true},
		{"wrong platform", enc(ok), "windows", true},
		{"bad id", enc(mut(func(p *agentproto.PrivateInstallParams) { p.PackageID = "../x" })), "linux", true},
		{"bad hash", enc(mut(func(p *agentproto.PrivateInstallParams) { p.SHA256 = "abc" })), "linux", true},
		{"too big", enc(mut(func(p *agentproto.PrivateInstallParams) { p.Size = agentproto.MaxPrivatePackage + 1 })), "linux", true},
		{"unknown action", enc(mut(func(p *agentproto.PrivateInstallParams) { p.Action = "format" })), "linux", true},
		{"exe uninstall", enc(mut(func(p *agentproto.PrivateInstallParams) { p.InstallerType, p.Action = "exe", "uninstall" })), "windows", true},
		{"option as name", enc(mut(func(p *agentproto.PrivateInstallParams) { p.Action, p.Name = "uninstall", "-rf" })), "linux", true},
		{"unknown type", enc(mut(func(p *agentproto.PrivateInstallParams) { p.InstallerType = "sh" })), "linux", true},
	}
	for _, c := range cases {
		if _, err := parsePrivateParams(c.raw, c.goos); (err != nil) != c.bad {
			t.Errorf("%s: err = %v, want bad = %v", c.name, err, c.bad)
		}
	}
}

func TestInstallCommand(t *testing.T) {
	cases := []struct {
		kind, action, goos string
		prog               string
		args               []string
	}{
		{"msi", "install", "windows", `C:\Windows` + string(filepath.Separator) + "System32" + string(filepath.Separator) + "msiexec.exe", []string{"/i", "P", "/qn", "/norestart"}},
		{"msi", "uninstall", "windows", "", []string{"/x", "P", "/qn", "/norestart"}},
		{"exe", "install", "windows", "P", []string{"/S"}},
		{"deb", "install", "linux", "dpkg", []string{"--force-confold", "-i", "P"}},
		{"deb", "uninstall", "linux", "dpkg", []string{"-r", "acme-agent"}},
		{"rpm", "install", "linux", "rpm", []string{"-i", "P"}},
		{"rpm", "upgrade", "linux", "rpm", []string{"-U", "P"}},
		{"rpm", "uninstall", "linux", "rpm", []string{"-e", "acme-agent"}},
	}
	for _, c := range cases {
		in := agentproto.PrivateInstallParams{Action: c.action, InstallerType: c.kind, Name: "acme-agent"}
		sysRoot := ""
		if c.goos == "windows" {
			sysRoot = `C:\Windows`
		}
		got := installCommand(in, "P", sysRoot)
		if !slices.Equal(got.args, c.args) || (c.prog != "" && got.prog != c.prog) {
			t.Errorf("%s %s: %s %v, want %s %v", c.kind, c.action, got.prog, got.args, c.prog, c.args)
		}
	}
	if got := installCommand(agentproto.PrivateInstallParams{Action: "install", InstallerType: "deb"}, "P", ""); !slices.Contains(got.env, "DEBIAN_FRONTEND=noninteractive") {
		t.Errorf("dpkg runs without DEBIAN_FRONTEND: %v", got.env)
	}
}

func TestInstallCommandArguments(t *testing.T) {
	msi := installCommand(agentproto.PrivateInstallParams{Action: "install", InstallerType: "msi", InstallArgs: `INSTALLDIR="C:\A B"`}, `C:\t\p.msi`, "")
	if want := `"msiexec.exe" /i "C:\t\p.msi" /qn /norestart INSTALLDIR="C:\A B"`; msi.line != want {
		t.Errorf("msi line = %s", msi.line)
	}
	exe := installCommand(agentproto.PrivateInstallParams{Action: "install", InstallerType: "exe", InstallArgs: "/VERYSILENT"}, `C:\t\p.exe`, "")
	if want := `"C:\t\p.exe" /VERYSILENT`; exe.line != want {
		t.Errorf("exe line = %s", exe.line)
	}
	un := installCommand(agentproto.PrivateInstallParams{Action: "uninstall", InstallerType: "exe", UninstallCommand: `"C:\Program Files\A\un.exe" /S`}, "", "")
	if un.prog != `C:\Program Files\A\un.exe` || un.line == "" {
		t.Errorf("uninstall = %+v", un)
	}
	x := installCommand(agentproto.PrivateInstallParams{Action: "uninstall", InstallerType: "msix", Detect: &agentproto.DetectionRule{Kind: "msix", Value: "Acme.App"}}, "", "")
	if !slices.Contains(x.env, "EASYRMM_NAME=Acme.App") || strings.Contains(strings.Join(x.args, " "), "Acme.App") {
		t.Errorf("the name belongs in the environment only: %+v", x)
	}
}

func TestCommandProgram(t *testing.T) {
	for cmd, ok := range map[string]bool{
		`C:\a\un.exe`: true, `"C:\Program Files\a\un.exe" /S`: true, `C:\Program Files\a\un.exe /S`: false,
		`un.exe /S`: false, `\\server\share\un.exe`: false, `cmd /c del`: false, "C:\\a\\un.exe /S\nx": false,
	} {
		if _, got := agentproto.CommandProgram(cmd); got != ok {
			t.Errorf("%q: %v, want %v", cmd, got, ok)
		}
	}
}

func TestDownloadResumes(t *testing.T) {
	body := []byte("!<arch>\npackage contents")
	src := &fakeSource{body: body, breakAt: 9}
	if _, err := download(context.Background(), src, privParams(body, "deb", "install"), t.TempDir()); err != nil {
		t.Fatal(err)
	}
	if !slices.Equal(src.offsets, []int64{0, 9}) {
		t.Errorf("offsets = %v", src.offsets)
	}
}

func TestDetectionRuleSkipsAndVerifies(t *testing.T) {
	kind := "deb"
	if runtime.GOOS == "windows" {
		kind = "msi"
	}
	marker := filepath.Join(t.TempDir(), "installed")
	body := []byte("package bytes")
	payload := func(action string) agentproto.JobPayload {
		in := privParams(body, kind, action)
		in.Detect = &agentproto.DetectionRule{Kind: agentproto.DetectFile, Value: marker}
		raw, _ := json.Marshal(in)
		return agentproto.JobPayload{Shell: agentproto.ShellNative, Script: agentproto.NativePrivateInstall, Params: raw, TimeoutSeconds: 60}
	}
	old := runInstaller
	defer func() { runInstaller = old }()
	ran, install := 0, false
	runInstaller = func(context.Context, launch) installRun {
		ran++
		if install {
			if err := os.WriteFile(marker, nil, 0o600); err != nil {
				t.Error(err)
			}
		}
		return installRun{}
	}
	run := func(action string) agentproto.ResultRequest {
		return privateInstall(context.Background(), payload(action), t.TempDir(), &fakeSource{body: body})
	}

	// Nothing to update or remove on a device without it.
	for _, a := range []string{"upgrade", "uninstall"} {
		if res := run(a); res.Status != agentproto.RunSucceeded || ran != 0 {
			t.Fatalf("%s: %+v, ran %d", a, res, ran)
		}
	}
	// An installer that leaves nothing behind has not installed it.
	if res := run("install"); res.Status != agentproto.RunFailed || !strings.Contains(res.Error, "not installed") {
		t.Fatalf("%+v", res)
	}
	install = true
	if res := run("install"); res.Status != agentproto.RunSucceeded || ran != 2 {
		t.Fatalf("%+v, ran %d", res, ran)
	}
	if res := run("install"); res.Status != agentproto.RunSucceeded || ran != 2 || !strings.Contains(res.Stdout, "Already installed") {
		t.Fatalf("%+v, ran %d", res, ran)
	}
}

func TestSuccessCode(t *testing.T) {
	if ok, _ := successCode("msi", 0); !ok {
		t.Error("0 fails")
	}
	if ok, note := successCode("msi", 3010); !ok || note == "" {
		t.Error("3010 is success with a note")
	}
	if ok, _ := successCode("deb", 3010); ok {
		t.Error("3010 only means a restart on Windows")
	}
	if ok, _ := successCode("exe", 1); ok {
		t.Error("1 succeeds")
	}
}

func TestDownloadChecksHash(t *testing.T) {
	body := []byte("!<arch>\npackage contents")
	in := privParams(body, "deb", "install")
	dir := t.TempDir()
	path, err := download(context.Background(), &fakeSource{body: body}, in, dir)
	if err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(path); string(got) != string(body) {
		t.Error("the file is not what was served")
	}
	cases := map[string]struct {
		src  *fakeSource
		want string
	}{
		"tampered":  {&fakeSource{body: []byte("!<arch>\npackage CONTENTS")}, "SHA-256"},
		"short":     {&fakeSource{body: body[:5]}, "size"},
		"too long":  {&fakeSource{body: append(slicesClone(body), 'x', 'y')}, "larger"},
		"transport": {&fakeSource{err: errors.New("connection reset")}, "connection reset"},
	}
	for name, c := range cases {
		_, err := download(context.Background(), c.src, in, t.TempDir())
		if err == nil || !strings.Contains(err.Error(), c.want) {
			t.Errorf("%s: err = %v, want %q", name, err, c.want)
		}
	}
}

func slicesClone(b []byte) []byte { return append([]byte(nil), b...) }

func TestPrivateInstallRuns(t *testing.T) {
	kind := "deb"
	if runtime.GOOS == "windows" {
		kind = "msi"
	}
	body := []byte("package bytes")
	in := privParams(body, kind, "install")
	raw, _ := json.Marshal(in)
	payload := agentproto.JobPayload{Shell: agentproto.ShellNative, Script: agentproto.NativePrivateInstall, Params: raw, TimeoutSeconds: 60}
	next := func(context.Context, agentproto.JobPayload, string) agentproto.ResultRequest {
		return agentproto.ResultRequest{Status: "next"}
	}
	old := runInstaller
	defer func() { runInstaller = old }()

	var ran []string
	runInstaller = func(_ context.Context, c launch) installRun {
		ran = append([]string{c.prog}, c.args...)
		if _, err := os.Stat(c.args[len(c.args)-1]); kind == "deb" && err != nil {
			t.Errorf("the package is not on disk when the installer runs: %v", err)
		}
		return installRun{stdout: "done"}
	}
	src := &fakeSource{body: body}
	res := WithPrivateInstall(next, src)(context.Background(), payload, t.TempDir())
	if res.Status != agentproto.RunSucceeded || res.ExitCode == nil || *res.ExitCode != 0 || res.Stdout != "done" {
		t.Errorf("%+v", res)
	}
	if src.got != in.PackageID || len(ran) == 0 {
		t.Errorf("downloaded %q, ran %v", src.got, ran)
	}

	// The installer's failure is a failed run with its exit code.
	runInstaller = func(context.Context, launch) installRun {
		return installRun{code: 100, stderr: "dependency problems", err: errors.New("exit status 100")}
	}
	res = WithPrivateInstall(next, src)(context.Background(), payload, t.TempDir())
	if res.Status != agentproto.RunFailed || res.ExitCode == nil || *res.ExitCode != 100 || res.Stderr != "dependency problems" {
		t.Errorf("%+v", res)
	}

	// A wrong hash never reaches the installer.
	runInstaller = func(context.Context, launch) installRun {
		t.Error("the installer ran on a package that failed its hash")
		return installRun{}
	}
	res = WithPrivateInstall(next, &fakeSource{body: []byte("other bytes!")})(context.Background(), payload, t.TempDir())
	if res.Status != agentproto.RunFailed {
		t.Errorf("%+v", res)
	}

	// Other jobs go to the next executor.
	other := agentproto.JobPayload{Shell: agentproto.ShellSh, Script: "true"}
	if res := WithPrivateInstall(next, src)(context.Background(), other, t.TempDir()); res.Status != "next" {
		t.Errorf("%+v", res)
	}
}
