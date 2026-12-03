//go:build integration

package jobs

import (
	"errors"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// TestRegistryBulkChange: one change on two devices needs step-up and the
// count typed, refuses a masked value, makes one run per device and one
// record per organization, and Undo on all makes an undo for each device that
// ran it and names the one that did not.
func TestRegistryBulkChange(t *testing.T) {
	r := writeFixture(t)
	pc2 := r.device(r.hq, "PC-13", "windows")
	if _, err := r.svc.Poll(r.ctx, pc2, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	app := []string{"SOFTWARE", "Vendor", "App"}
	in := RegistryBulkInput{
		DeviceIDs: []uuid.UUID{r.pc, pc2}, Hive: "HKLM", ConfirmCount: 2,
		Items: []RegistryItemIn{dwordItem(app, "Level", 5)},
	}

	// Step-up first.
	r.svc.SetStepUp(stepUpStub{err: errors.New("step up required")})
	if _, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in); err == nil {
		t.Fatal("a bulk change without step-up")
	}
	r.svc.SetStepUp(stepUpStub{})
	defer r.svc.SetStepUp(nil)

	// The count typed is the number of devices.
	bad := in
	bad.ConfirmCount = 1
	_, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, bad)
	fieldErr(t, err, "confirmCount", "Type 2")

	// A masked value is set on one device at a time.
	masked := in
	masked.Items = []RegistryItemIn{{Action: agentproto.ActSetValue, Path: app, Name: sPtr("ApiToken"), Type: 1, Value: &RegistryValueIn{Text: sPtr("x")}}}
	_, err = r.svc.CreateRegistryBulkChange(r.ctx, r.tech, masked)
	fieldErr(t, err, "items", "masked value")

	// Registry edit at every device's site.
	_, err = r.svc.CreateRegistryBulkChange(r.ctx, r.reader, in)
	if err == nil {
		t.Fatal("a reader made a bulk change")
	}

	run, err := r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in)
	if err != nil {
		t.Fatal(err)
	}
	if run.Devices != 2 || len(run.Runs) != 2 {
		t.Fatalf("%+v", run)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.change' AND details->>'bulk' = 'true' AND details->>'deviceCount' = '2'`); n != "1" {
		t.Errorf("%s bulk records, want one for the organization", n)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.change'`); n != "1" {
		t.Errorf("%s change records, want 1", n)
	}

	// The devices are busy until the change finishes.
	_, err = r.svc.CreateRegistryBulkChange(r.ctx, r.tech, in)
	if e, ok := apperr.As(err); !ok || e.Code != "changes_open" {
		t.Fatalf("a second change while one waits: %v", err)
	}

	// PC-12 makes it; PC-13 never answers.
	got := r.deliver()
	if len(got) != 1 {
		t.Fatalf("%d payloads for PC-12", len(got))
	}
	inp, _ := agentproto.DecodeRegistryInput(got[0].Input)
	var pcRun = run.Runs[0].RunID
	for _, one := range run.Runs {
		if one.DeviceID == r.pc {
			pcRun = one.RunID
		}
	}
	old, neu := dwordBytes(1), dwordBytes(5)
	r.answer(pcRun, agentproto.RunSucceeded, changeLines(inp,
		[]agentproto.RegBackup{{I: 0, Action: "set_value", Path: app, Name: sPtr("Level"), Existed: true, Type: 4, Size: 4, Data: b64s(old)}},
		[]agentproto.RegOutcome{{I: 0, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 4, Size: 4, Data: b64s(neu), SHA256: agentproto.DataSHA256(neu)}}}), nil)
	if n := r.str(`SELECT count(*)::text FROM registry_changes WHERE run_id = $1`, pcRun); n != "1" {
		t.Fatalf("%s change rows for PC-12", n)
	}

	_, err = r.svc.UndoRegistryBulkChange(r.ctx, r.other, run.JobID, 1, false)
	fieldErr(t, err, "confirmCount", "Type 2")
	res, err := r.svc.UndoRegistryBulkChange(r.ctx, r.other, run.JobID, 2, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(res.Undone) != 1 || res.Undone[0].DeviceID != r.pc || len(res.Skipped) != 1 || res.Skipped[0].DeviceID != pc2 {
		t.Fatalf("undo on all: %+v", res)
	}
	r.svc.SetStepUp(stepUpStub{err: errors.New("step up required")})
	if _, err := r.svc.UndoRegistryBulkChange(r.ctx, r.tech, run.JobID, 2, false); err == nil {
		t.Fatal("undo on all without step-up")
	}
}
