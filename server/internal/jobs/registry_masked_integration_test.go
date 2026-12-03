//go:build integration

package jobs

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// revealLines are the lines of a reveal as the agent writes them: the masked
// value's data once, in base64.
func revealLines(path []string, name string, typ uint32, data []byte) []string {
	return []string{
		line(agentproto.RegBegin{T: "begin", V: 1, Op: "reveal", Hive: "HKLM", View: "64", Path: path, Rules: 1, AgentVersion: "1.5.0", Arch: "x64"}),
		line(agentproto.RegValue{T: "value", Name: name, Type: typ, Size: len(data), Masked: true, Base64: b64s(data)}),
		line(agentproto.RegEnd{T: "end", Complete: true, ElapsedMS: 3}),
	}
}

// TestRegistryRevealKeepsMaskedDataApart: a reveal is a read that needs
// step-up and is shown only to the person who asked; the data goes into the
// masked store, never into the result; a second reveal call reads the store
// through the definer function and is recorded without the data.
func TestRegistryRevealKeepsMaskedDataApart(t *testing.T) {
	r := writeFixture(t)
	app := []string{"SOFTWARE", "Vendor", "App"}
	secret := utf16z("hunter2-marker")
	in := RegistryQueryInput{DeviceID: r.pc, Op: agentproto.RegOpReveal, Hive: "HKLM", Path: app, ValueName: sPtr("ApiToken")}

	// Step-up is needed to ask.
	_, err := r.svc.CreateRegistryQuery(r.ctx, r.tech, in)
	if err == nil {
		t.Fatal("a reveal without step-up")
	}
	r.svc.SetStepUp(stepUpStub{})
	defer r.svc.SetStepUp(nil)
	_, err = r.svc.CreateRegistryQuery(r.ctx, r.reader, in)
	fieldErr(t, err, "deviceIds", "You cannot read the registry on PC-12")
	// An agent that lists only the reads is sent none.
	old := r.device(r.hq, "PC-V1", "windows")
	if _, err := r.svc.Poll(r.ctx, old, registryAccepts); err != nil {
		t.Fatal(err)
	}
	oldIn := in
	oldIn.DeviceID = old
	_, err = r.svc.CreateRegistryQuery(r.ctx, r.tech, oldIn)
	fieldErr(t, err, "deviceIds", "too old")

	run, err := r.svc.CreateRegistryQuery(r.ctx, r.tech, in)
	if err != nil {
		t.Fatal(err)
	}
	got := r.deliver()
	if len(got) != 1 {
		t.Fatalf("%d jobs", len(got))
	}
	inp, err := agentproto.DecodeRegistryInput(got[0].Input)
	if err != nil || inp.Op != "reveal" || inp.V != 2 {
		t.Fatalf("%s %v", got[0].Input, err)
	}
	r.answer(run.RunID, agentproto.RunSucceeded, revealLines(app, "ApiToken", 1, secret), nil)

	view, err := r.svc.ReadRegistryResult(r.ctx, r.tech, run.RunID)
	if err != nil || len(view.Values) != 1 {
		t.Fatalf("%+v %v", view, err)
	}
	v := view.Values[0]
	if !v.Masked || v.Base64 != "" || v.Ref == "" || v.Text != nil {
		t.Fatalf("the read shows the data, or has no reference: %+v", v)
	}
	if n := r.ownerStr(`SELECT count(*)::text FROM job_runs WHERE id = $1 AND result::text LIKE '%' || $2 || '%'`, run.RunID, b64s(secret)); n != "0" {
		t.Errorf("the data is in the result")
	}
	ref := uuid.MustParse(v.Ref)

	// Only the person who asked, with permissions and a stepped-up session.
	if _, err := r.svc.RevealMasked(r.ctx, r.other, ref); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("another technician revealed it: %v", err)
	}
	if _, err := r.svc.RevealMasked(r.ctx, r.reader, ref); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a read-only user: %v", err)
	}
	r.svc.SetStepUp(stepUpStub{err: errors.New("step up required")})
	if _, err := r.svc.RevealMasked(r.ctx, r.tech, ref); err == nil {
		t.Error("revealed without step-up")
	}
	r.svc.SetStepUp(stepUpStub{})
	rv, err := r.svc.RevealMasked(r.ctx, r.tech, ref)
	if err != nil {
		t.Fatal(err)
	}
	if rv.Value.Text == nil || *rv.Value.Text != "hunter2-marker" || strings.Join(rv.Path, `\`) != `SOFTWARE\Vendor\App` {
		t.Fatalf("%+v", rv)
	}
	// Recorded in the same transaction, without the data.
	d := r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.reveal' AND outcome = 'success'`)
	for _, want := range []string{`"valueName": "ApiToken"`, `"size": 30`, `"steppedUp": true`, `Vendor\\App`} {
		if !strings.Contains(d, want) {
			t.Errorf("the record lacks %s: %s", want, d)
		}
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%hunter2%' OR details::text LIKE '%' || $1 || '%'`, b64s(secret)); n != "0" {
		t.Errorf("the data is in %s records", n)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.reveal' AND outcome = 'denied'`); n != "1" {
		t.Errorf("%s denied reveals, want 1 (another technician: bounded to one per target)", n)
	}

	// A value the server's rules do not mask is not kept apart, whatever the agent says.
	plain := r.ask(RegistryQueryInput{Op: agentproto.RegOpReveal, Hive: "HKLM", Path: app, ValueName: sPtr("Level")})
	r.deliver()
	r.answer(plain.RunID, agentproto.RunSucceeded, revealLines(app, "Level", 1, utf16z("plain")), nil)
	pv, err := r.svc.ReadRegistryResult(r.ctx, r.tech, plain.RunID)
	if err != nil || len(pv.Values) != 1 || pv.Values[0].Ref != "" || pv.Values[0].Base64 != "" {
		t.Errorf("an unmasked value kept apart: %+v %v", pv, err)
	}
}

// TestRegistryRemoveChangeData: the input, every run's result and the masked
// values go together, by someone who is not the author; undo goes with them.
func TestRegistryRemoveChangeData(t *testing.T) {
	r := writeFixture(t)
	r.svc.SetStepUp(stepUpStub{})
	defer r.svc.SetStepUp(nil)
	app := []string{"SOFTWARE", "Vendor", "App"}
	items := []RegistryItemIn{{Action: agentproto.ActSetValue, Path: app, Name: sPtr("ApiToken"), Type: 1, Value: &RegistryValueIn{Text: sPtr("new")}}}
	run, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: items})
	if err != nil {
		t.Fatal(err)
	}
	inp, _ := agentproto.DecodeRegistryInput(r.deliver()[0].Input)
	// While it runs, nothing is removed.
	if _, err := r.svc.RemoveRegistryChangeData(r.ctx, r.other, run.JobID); err == nil {
		t.Error("data removed while the change runs")
	}
	r.answer(run.RunID, agentproto.RunSucceeded, changeLines(inp,
		[]agentproto.RegBackup{{I: 0, Action: "set_value", Path: app, Name: sPtr("ApiToken"), Existed: true, Type: 1, Size: 16, Data: b64s(utf16z("old-secret"))}},
		[]agentproto.RegOutcome{{I: 0, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 1, Size: 8}}}), nil)

	// Not the author; and not a person without the permissions.
	_, err = r.svc.RemoveRegistryChangeData(r.ctx, r.tech, run.JobID)
	if e, ok := apperr.As(err); !ok || e.Code != "not_author" {
		t.Fatalf("the author removed it: %v", err)
	}
	if _, err := r.svc.RemoveRegistryChangeData(r.ctx, r.reader, run.JobID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("a read-only user: %v", err)
	}
	if n := r.ownerStr(`SELECT count(*)::text FROM registry_masked_values WHERE job_id = $1 AND data IS NOT NULL`, run.JobID); n != "2" {
		t.Fatalf("the masked data: %s", n)
	}

	out, err := r.svc.RemoveRegistryChangeData(r.ctx, r.other, run.JobID)
	if err != nil {
		t.Fatal(err)
	}
	if out.Results != 1 || out.MaskedValues != 2 || out.InputBytes == 0 {
		t.Errorf("%+v", out)
	}
	if n := r.ownerStr(`SELECT count(*)::text FROM registry_masked_values WHERE job_id = $1 AND data IS NOT NULL`, run.JobID); n != "0" {
		t.Errorf("masked data left: %s", n)
	}
	if n := r.ownerStr(`SELECT count(*)::text FROM job_inputs WHERE job_id = $1 AND input IS NOT NULL`, run.JobID); n != "0" {
		t.Errorf("input left: %s", n)
	}
	// The rows of the change stay; undo is gone.
	if n := r.str(`SELECT count(*)::text FROM registry_changes WHERE run_id = $1`, run.RunID); n != "1" {
		t.Errorf("%s change rows", n)
	}
	_, err = r.svc.CreateRegistryUndo(r.ctx, r.tech, run.RunID, false, "")
	if e, ok := apperr.As(err); !ok || e.Code != "undo_unavailable" {
		t.Errorf("undo after removal: %v", err)
	}
	rows, _ := r.svc.ListRegistryChanges(r.ctx, r.tech, r.pc, 10)
	if len(rows) != 1 || rows[0].CanUndo {
		t.Errorf("undo is offered: %+v", rows)
	}
	if _, err := r.svc.RemoveRegistryChangeData(r.ctx, r.other, run.JobID); err == nil {
		t.Error("removed twice")
	}
	d := r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.data_remove' AND outcome = 'success'`)
	if !strings.Contains(d, `"maskedValues": 2`) || strings.Contains(d, "old-secret") {
		t.Errorf("the record: %s", d)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.data_remove' AND outcome = 'denied'`); n != "2" {
		t.Errorf("%s denied removals, want 2 (the author and the read-only user)", n)
	}
}

// TestRegistryImportRollbackIsRecorded: an import that was stopped and put
// back by the agent is shown as rolled back, and an undo skips what was put
// back.
func TestRegistryImportRollbackIsRecorded(t *testing.T) {
	r := writeFixture(t)
	file := "Windows Registry Editor Version 5.00\n\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\Vendor\\App]\n\"Level\"=dword:00000003\n\"Name\"=dword:00000004\n"
	run, err := r.svc.CreateRegistryImport(r.ctx, r.tech, importIn(r, file))
	if err != nil {
		t.Fatal(err)
	}
	inp, _ := agentproto.DecodeRegistryInput(r.deliver()[0].Input)
	if !inp.StopOnError || len(inp.Items) < 3 {
		t.Fatalf("%+v", inp)
	}
	last := len(inp.Items) - 1
	var backups []agentproto.RegBackup
	var outcomes []agentproto.RegOutcome
	for i := 0; i < last; i++ {
		it := inp.Items[i]
		b := agentproto.RegBackup{I: i, Action: it.Action, Path: it.Path, Name: it.Name}
		if it.Action == agentproto.ActSetValue {
			b.Existed, b.Type, b.Size, b.Data = true, 4, 4, b64s(dwordBytes(1))
		}
		backups = append(backups, b)
		outcomes = append(outcomes, agentproto.RegOutcome{I: i, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: it.Type, Size: 4}})
	}
	outcomes = append(outcomes, agentproto.RegOutcome{I: last, OK: false, Code: "access_denied", Message: "Windows denied the change."})
	lines := changeLines(inp, backups, outcomes)
	// The agent put back the last item it made, and could not put back the one before.
	rb1 := agentproto.RegRollback{T: "rollback", I: last - 1, OK: true}
	rb2 := agentproto.RegRollback{T: "rollback", I: last - 2, OK: false, Message: "It could not be put back: changed since."}
	lines = append(lines[:len(lines)-1], line(rb1), line(rb2), lines[len(lines)-1])
	r.answer(run.RunID, agentproto.RunSucceeded, lines, nil)

	if st := r.str(`SELECT status FROM job_runs WHERE id = $1`, run.RunID); st != "succeeded" {
		t.Fatalf("the run: %s", st)
	}
	if c := r.str(`SELECT code||'/'||ok::text FROM registry_changes WHERE run_id = $1 AND item_index = $2`, run.RunID, last-1); c != "rolled_back/false" {
		t.Errorf("the item put back: %s", c)
	}
	if c := r.str(`SELECT code||'/'||ok::text||'/'||message FROM registry_changes WHERE run_id = $1 AND item_index = $2`, run.RunID, last-2); !strings.HasPrefix(c, "changed/true/") || !strings.Contains(c, "could not be put back") {
		t.Errorf("the item that could not be put back: %s", c)
	}
	// A rollback for an item that was not made is not kept.
	bad := append([]string{}, lines...)
	bad = append(bad[:len(bad)-1], line(agentproto.RegRollback{T: "rollback", I: last, OK: true}), bad[len(bad)-1])
	run2, err := r.svc.CreateRegistryImport(r.ctx, r.tech, importIn(r, file))
	if err != nil {
		t.Fatal(err)
	}
	r.exec(`UPDATE job_runs SET status = 'failed', error = 'test', finished_at = now() WHERE id = $1`, run.RunID)
	r.deliver()
	r.answer(run2.RunID, agentproto.RunSucceeded, bad, nil)
	if st := r.str(`SELECT status FROM job_runs WHERE id = $1`, run2.RunID); st != "failed" {
		t.Errorf("a rollback of an item that was not made was kept: %s", st)
	}

	// The undo of the first run skips the item the run put back.
	r.exec(`UPDATE job_runs SET status = 'succeeded' WHERE id = $1`, run.RunID)
	res := &agentproto.RegistryResult{Backups: backups, Outcomes: outcomes, Rollbacks: []agentproto.RegRollback{rb1, rb2}}
	items, err := undoItems(inp, res, false)
	if err != nil {
		t.Fatal(err)
	}
	if len(items) != last-1 {
		t.Errorf("%d items to put back, want %d (one was put back already)", len(items), last-1)
	}
}
