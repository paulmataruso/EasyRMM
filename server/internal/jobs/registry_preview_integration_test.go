//go:build integration

package jobs

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// TestRegistryImportPreviewComparesWithTheComputer: the preview starts a read
// that carries each operation's hash and never its data, and its result gives
// the differences; a result that is not for the items is not kept; an agent
// too old for it leaves the preview with the operations and a note.
func TestRegistryImportPreviewComparesWithTheComputer(t *testing.T) {
	r := writeFixture(t)
	pv, err := r.svc.PreviewRegistryImport(r.ctx, r.tech, importIn(r, importFile))
	if err != nil {
		t.Fatal(err)
	}
	if pv.DiffRunID == nil || pv.DiffNote != "" {
		t.Fatalf("no comparison: %+v", pv)
	}
	got := r.deliver()
	if len(got) != 1 {
		t.Fatalf("%d jobs", len(got))
	}
	inp, err := agentproto.DecodeRegistryInput(got[0].Input)
	if err != nil || inp.Op != "preview" || inp.V != 2 || len(inp.Preview) != 7 {
		t.Fatalf("%s %v", got[0].Input, err)
	}
	if strings.Contains(string(got[0].Input), "hunter2-marker") || strings.Contains(string(got[0].Input), b64s(utf16z("hunter2-marker"))) {
		t.Error("the file's data is in the preview's input")
	}
	var setItem int
	for i, it := range inp.Preview {
		if it.Action == agentproto.ActSetValue && it.Name != nil && *it.Name == "Name" {
			setItem = i
			if it.SHA256 != agentproto.DataSHA256(utf16z("hunter2-marker")) || it.Type != 1 {
				t.Errorf("the hash: %+v", it)
			}
		}
	}
	lines := []string{line(agentproto.RegBegin{T: "begin", V: 1, Op: "preview", Hive: "HKLM", View: "64", Path: []string{}, Rules: 1, AgentVersion: "1.5.0", Arch: "x64"})}
	for i := range inp.Preview {
		d := agentproto.RegDiff{T: "diff", I: i, State: "added"}
		if i == setItem {
			d = agentproto.RegDiff{T: "diff", I: i, State: "changed", Type: 1, Size: 6, Owner: "owner", Policy: "Corp baseline", Hardening: "autoplay"}
		}
		lines = append(lines, line(d))
	}
	lines = append(lines, line(agentproto.RegEnd{T: "end", Complete: true, ElapsedMS: 9}))
	r.answer(*pv.DiffRunID, agentproto.RunSucceeded, lines, nil)
	view, err := r.svc.ReadRegistryResult(r.ctx, r.tech, *pv.DiffRunID)
	if err != nil || len(view.Diffs) != 7 {
		t.Fatalf("%+v %v", view, err)
	}
	if d := view.Diffs[setItem]; d.State != "changed" || d.Owner != "owner" || d.Hardening != "autoplay" {
		t.Errorf("%+v", d)
	}
	// Another person cannot read the asker's comparison.
	if _, err := r.svc.ReadRegistryResult(r.ctx, r.other, *pv.DiffRunID); err == nil {
		t.Error("another technician read the comparison")
	}
	// A line for no item is not kept.
	pv2, err := r.svc.PreviewRegistryImport(r.ctx, r.tech, importIn(r, importFile))
	if err != nil || pv2.DiffRunID == nil {
		t.Fatalf("%+v %v", pv2, err)
	}
	r.deliver()
	r.answer(*pv2.DiffRunID, agentproto.RunSucceeded, []string{lines[0], line(agentproto.RegDiff{T: "diff", I: 40, State: "added"}), lines[len(lines)-1]}, nil)
	if st := r.str(`SELECT status FROM job_runs WHERE id = $1`, *pv2.DiffRunID); st != "failed" {
		t.Errorf("a line for no item was kept: %s", st)
	}

	// An agent that lists only the reads: the operations, and a note.
	old := r.device(r.hq, "PC-V1", "windows")
	if _, err := r.svc.Poll(r.ctx, old, registryAccepts); err != nil {
		t.Fatal(err)
	}
	in := importIn(r, importFile)
	in.DeviceID = old
	pv3, err := r.svc.PreviewRegistryImport(r.ctx, r.tech, in)
	if err != nil || pv3.DiffRunID != nil || !strings.Contains(pv3.DiffNote, "too old") || pv3.Operations != 7 {
		t.Errorf("%+v %v", pv3, err)
	}
}

// TestRegistryPrepareCanSkipItsWarnings: the console asks for the prepare
// without the owner and hardening warnings first, and for them after; only a
// prepare may skip them.
func TestRegistryPrepareCanSkipItsWarnings(t *testing.T) {
	r := writeFixture(t)
	app := []string{"SOFTWARE", "Vendor", "App"}
	run, err := r.svc.CreateRegistryQuery(r.ctx, r.tech, RegistryQueryInput{DeviceID: r.pc, Op: agentproto.RegOpPrepare, Hive: "HKLM", Path: app, ValueName: sPtr("Level"), SkipWarnings: true})
	if err != nil {
		t.Fatal(err)
	}
	got := r.deliver()
	inp, err := agentproto.DecodeRegistryInput(got[0].Input)
	if err != nil || inp.Op != "prepare" || !inp.SkipWarnings {
		t.Fatalf("%s %v", got[0].Input, err)
	}
	r.exec(`UPDATE job_runs SET status = 'failed', error = 'test', finished_at = now() WHERE id = $1`, run.RunID)
	_, err = r.svc.CreateRegistryQuery(r.ctx, r.tech, RegistryQueryInput{DeviceID: r.pc, Op: agentproto.RegOpList, Hive: "HKLM", Path: app, SkipWarnings: true})
	fieldErr(t, err, "input", "only a prepare")
}
