package hardware

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A fake tool on the PATH is found by name and run with the fixed show
// arguments; its nonzero exit status still returns the JSON it printed.
func TestRunRAIDToolWithAFakeOne(t *testing.T) {
	dir := t.TempDir()
	script := "#!/bin/sh\necho \"$@\" > " + filepath.Join(dir, "args") + "\necho '{\"Controllers\":[]}'\nexit 1\n"
	if err := os.WriteFile(filepath.Join(dir, "perccli64"), []byte(script), 0o700); err != nil { //nolint:gosec // a test script
		t.Fatal(err)
	}
	t.Setenv("PATH", dir+":/usr/bin:/bin")
	path := findRAIDTool()
	if path != filepath.Join(dir, "perccli64") {
		t.Fatalf("found %q", path)
	}
	out, err := runRAIDTool(path)(t.Context(), "/call", "show", "all", "J")
	if err != nil || !strings.Contains(string(out), "Controllers") {
		t.Fatalf("%q %v", out, err)
	}
	if args, _ := os.ReadFile(filepath.Join(dir, "args")); string(args) != "/call show all J\n" {
		t.Errorf("arguments %q", args)
	}
	// The whole reader goes through it, and names the tool.
	var rep agentproto.HardwareReport
	(&Reader{}).useRAIDTool(t.Context(), &rep)
	if h := rep.HardwareRAID; h == nil || h.State != agentproto.FactRead || h.Tool != "perccli64" {
		t.Errorf("%+v", h)
	}
	// A tool that cannot be started is an error, not an empty answer.
	if _, err := runRAIDTool(filepath.Join(dir, "missing"))(t.Context(), "/call"); err == nil {
		t.Error("a missing tool ran")
	}
}

// With no tool installed, a disk behind a controller says which tool to install; without such a disk, nothing is reported.
func TestUseRAIDToolWithoutOne(t *testing.T) {
	t.Setenv("PATH", t.TempDir())
	r := &Reader{}
	var rep agentproto.HardwareReport
	r.useRAIDTool(t.Context(), &rep)
	if rep.HardwareRAID != nil {
		t.Errorf("a section with no controller: %+v", rep.HardwareRAID)
	}
	rep.Disks = []agentproto.DiskHealth{{Name: "sda", Reason: agentproto.ReasonRAIDController, State: agentproto.FactUnavailable}}
	r.useRAIDTool(t.Context(), &rep)
	if h := rep.HardwareRAID; h == nil || h.State != agentproto.FactUnavailable || h.Reason != agentproto.ReasonNoRAIDTool || h.Detail == "" {
		t.Errorf("%+v", h)
	}
}
