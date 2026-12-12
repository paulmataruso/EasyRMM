package agents

import (
	"io"
	"os"
	"path/filepath"
	"testing"
)

// The Windows Quick Assist runner is the agent linked as a window program: a
// file beside the builds that is served only as the runner (ADR-0080).
func TestBuildsRunner(t *testing.T) {
	dir := t.TempDir()
	for name, body := range map[string]string{
		"easyrmm-agent-windows-amd64.exe":        "agent-amd64",
		"easyrmm-agent-windows-arm64.exe":        "agent-arm64",
		"easyrmm-agent-linux-amd64":              "agent-linux",
		"easyrmm-quick-assist-windows-amd64.exe": "gui-amd64",
		"easyrmm-quick-assist-windows-arm64.exe": "gui-arm64",
		"easyrmm-quick-assist-windows-386.exe":   "ignored",
		"easyrmm-quick-assist-linux-amd64":       "ignored",
	} {
		if err := os.WriteFile(filepath.Join(dir, name), []byte(body), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	b, err := LoadBuilds(dir)
	if err != nil {
		t.Fatal(err)
	}
	if len(b.List()) != 3 || len(b.Release()) != 3 {
		t.Errorf("the runner is no agent build: %+v", b.List())
	}
	if _, ok := b.Find("easyrmm-quick-assist-windows-amd64.exe"); ok {
		t.Error("the runner can be found as an agent build")
	}
	for arch, want := range map[string]string{"amd64": "gui-amd64", "arm64": "gui-arm64"} {
		r, ok := b.ForRunner("windows", arch)
		if !ok || r.File != "easyrmm-quick-assist-windows-"+arch+".exe" || r.OS != "windows" || r.Arch != arch || r.SHA256 == "" || r.Size != int64(len(want)) {
			t.Fatalf("%s runner: %+v %v", arch, r, ok)
		}
		f, got, err := b.Open(r.File)
		if err != nil {
			t.Fatal(err)
		}
		body, _ := io.ReadAll(f)
		_ = f.Close()
		if string(body) != want || got.SHA256 != r.SHA256 {
			t.Errorf("%s: opened %q", arch, body)
		}
	}
	// Linux has no window program: the agent is the runner.
	if r, ok := b.ForRunner("linux", "amd64"); !ok || r.File != "easyrmm-agent-linux-amd64" {
		t.Errorf("linux runner: %+v %v", r, ok)
	}
	if _, ok := b.ForRunner("linux", "arm64"); ok {
		t.Error("a runner for a platform with no build")
	}
	if a, ok := RunnerFile("easyrmm-quick-assist-windows-amd64.exe"); !ok || a != "amd64" {
		t.Error("RunnerFile")
	}

	// Where only a signed agent may be served, or the release's is withheld,
	// the served file is the runner: the unsigned window program is never
	// handed out in its place.
	b.serve(nil, map[string]bool{"easyrmm-agent-windows-amd64.exe": true})
	if r, ok := b.ForRunner("windows", "amd64"); ok && r.File == "easyrmm-quick-assist-windows-amd64.exe" {
		t.Errorf("a withheld build's runner was served: %+v", r)
	}
	if r, ok := b.ForRunner("windows", "arm64"); !ok || r.File != "easyrmm-quick-assist-windows-arm64.exe" {
		t.Errorf("another architecture was affected: %+v", r)
	}
	signed := map[string]signedContent{"easyrmm-agent-windows-arm64.exe": {build: Build{OS: "windows", Arch: "arm64", File: "easyrmm-agent-windows-arm64.exe"}, content: []byte("signed")}}
	b.serve(signed, nil)
	if r, _ := b.ForRunner("windows", "arm64"); r.File != "easyrmm-agent-windows-arm64.exe" {
		t.Errorf("the signed agent is not the runner: %+v", r)
	}
}
