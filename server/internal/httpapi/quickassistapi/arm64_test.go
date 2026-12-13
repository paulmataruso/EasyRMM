package quickassistapi

import (
	"bytes"
	"io"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/agents"
)

type fakeBuilds map[string]agents.Build

func (f fakeBuilds) ForRunner(goos, goarch string) (agents.Build, bool) {
	b, ok := f[goos+"/"+goarch]
	return b, ok
}

func (fakeBuilds) Open(string) (io.ReadSeekCloser, agents.Build, error) {
	return nil, agents.Build{}, io.EOF
}

// The link page lists the hash of the program of every platform and architecture
// the server has, the Arm ones included (ADR-0080), and leaves out a build it lacks
// or one with no hash.
func TestPageListsEveryRunnerWithItsHash(t *testing.T) {
	a := New(nil, nil, fakeBuilds{
		"windows/amd64": {SHA256: "aa11", Size: 10},
		"windows/arm64": {SHA256: "bb22", Size: 11},
		"linux/amd64":   {SHA256: "cc33", Size: 12},
		"linux/arm64":   {SHA256: "dd44", Size: 13},
		"linux/arm":     {SHA256: "ee55", Size: 14},
	})
	got := a.programs()
	if len(got) != 4 {
		t.Fatalf("%+v", got)
	}
	want := []string{"Windows amd64", "Windows arm64", "Linux amd64", "Linux arm64"}
	for i, w := range want {
		if got[i].Label != w {
			t.Errorf("program %d is %q, want %q", i, got[i].Label, w)
		}
	}
	var b bytes.Buffer
	if err := pageTmpl.Execute(&b, pageData{OK: true, Organization: "Acme", Path: "/qa/x", Programs: got}); err != nil {
		t.Fatal(err)
	}
	for _, s := range []string{"bb22", "dd44", "Windows arm64", "Linux arm64", "sha256sum", "Get-FileHash -InputStream"} {
		if !strings.Contains(b.String(), s) {
			t.Errorf("the page lacks %q", s)
		}
	}
	if strings.Contains(b.String(), "ee55") {
		t.Error("the page lists a build the runner does not use")
	}
	if got := New(nil, nil, fakeBuilds{"windows/arm64": {Size: 1}}).programs(); len(got) != 0 {
		t.Errorf("a build with no hash was listed: %+v", got)
	}
}

// The shell script picks the Arm program on an Arm computer.
func TestRunScriptChoosesArm(t *testing.T) {
	var b bytes.Buffer
	if err := runScriptTmpl.Execute(&b, struct {
		Server, Base, Pin string
		HTTPS             bool
	}{"https://rmm.example.com", "https://rmm.example.com/qa/x", "", true}); err != nil {
		t.Fatal(err)
	}
	s := b.String()
	for _, w := range []string{"aarch64 | arm64) ARCH=arm64", "x86_64 | amd64) ARCH=amd64", "arch=$ARCH"} {
		if !strings.Contains(s, w) {
			t.Errorf("the script lacks %q", w)
		}
	}
}
