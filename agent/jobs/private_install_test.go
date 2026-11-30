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
}

func (f *fakeSource) Package(_ context.Context, id string, w io.Writer) error {
	f.got = id
	if f.err != nil {
		return f.err
	}
	_, err := w.Write(f.body)
	return err
}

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
		prog, args, _ := installCommand(in, "P", c.goos, `C:\Windows`)
		if !slices.Equal(args, c.args) || (c.prog != "" && prog != c.prog && runtime.GOOS != "windows") {
			t.Errorf("%s %s: %s %v, want %s %v", c.kind, c.action, prog, args, c.prog, c.args)
		}
	}
	if _, _, env := installCommand(agentproto.PrivateInstallParams{Action: "install", InstallerType: "deb"}, "P", "linux", ""); !slices.Contains(env, "DEBIAN_FRONTEND=noninteractive") {
		t.Errorf("dpkg runs without DEBIAN_FRONTEND: %v", env)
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
		t.Error("3010 only means a restart to msiexec")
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
	runInstaller = func(_ context.Context, prog string, args []string, _ []string) installRun {
		ran = append([]string{prog}, args...)
		if _, err := os.Stat(args[len(args)-1]); kind == "deb" && err != nil {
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
	runInstaller = func(context.Context, string, []string, []string) installRun {
		return installRun{code: 100, stderr: "dependency problems", err: errors.New("exit status 100")}
	}
	res = WithPrivateInstall(next, src)(context.Background(), payload, t.TempDir())
	if res.Status != agentproto.RunFailed || res.ExitCode == nil || *res.ExitCode != 100 || res.Stderr != "dependency problems" {
		t.Errorf("%+v", res)
	}

	// A wrong hash never reaches the installer.
	runInstaller = func(context.Context, string, []string, []string) installRun {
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
