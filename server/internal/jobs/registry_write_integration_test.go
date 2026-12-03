//go:build integration

package jobs

import (
	"encoding/base64"
	"errors"
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// An agent that lists the editor's writes.
var registryWriteAccepts = append([]string{agentproto.CapBuiltin(agentproto.BuiltinRegistry, 2)}, registryAccepts...)

func writeFixture(t *testing.T) *registryFixture {
	t.Helper()
	r := newRegistryFixture(t)
	if _, err := r.svc.Poll(r.ctx, r.pc, registryWriteAccepts); err != nil {
		t.Fatal(err)
	}
	return r
}

func sPtr(s string) *string { return &s }

func dwordItem(path []string, name string, n uint32) RegistryItemIn {
	return RegistryItemIn{Action: agentproto.ActSetValue, Path: path, Name: &name, Type: 4, Value: &RegistryValueIn{Number: u32(n)}}
}

func b64s(b []byte) string { return base64.StdEncoding.EncodeToString(b) }

func dwordBytes(n uint32) []byte { return []byte{byte(n), byte(n >> 8), byte(n >> 16), byte(n >> 24)} }

// TestRegistryChangeIsCheckedAndRecorded: who may change, which agents are
// sent one, refusals, protected paths with step-up and the typed name, the
// signed input, and the record of the creation.
func TestRegistryChangeIsCheckedAndRecorded(t *testing.T) {
	r := writeFixture(t)
	path := []string{"SOFTWARE", "Vendor", "App"}
	in := RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{dwordItem(path, "Level", 3)}}
	_, err := r.svc.CreateRegistryChange(r.ctx, r.reader, in)
	fieldErr(t, err, "deviceIds", "You cannot change the registry on PC-12")

	run, err := r.svc.CreateRegistryChange(r.ctx, r.tech, in)
	if err != nil {
		t.Fatal(err)
	}
	if k := r.str(`SELECT kind||' '||executor||' '||builtin||' '||lane||' '||array_to_string(requires, ',') FROM jobs WHERE id = $1`, run.JobID); k !=
		"registry_change builtin registry quick job.structured,builtin.registry.v2" {
		t.Errorf("the job: %s", k)
	}
	// The record: what is asked, the new number, and no string data on an unprotected path.
	d := r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.change'`)
	for _, want := range []string{`"operation": "change"`, `"action": "set_value"`, `"newNumber": "3"`, `"valueName": "Level"`, `Vendor\\App`} {
		if !strings.Contains(d, want) {
			t.Errorf("the record lacks %s: %s", want, d)
		}
	}

	// The agent is sent the signed input, without protectedConfirmed.
	got := r.deliver()
	if len(got) != 1 {
		t.Fatalf("%d jobs delivered", len(got))
	}
	inp, err := agentproto.DecodeRegistryInput(got[0].Input)
	if err != nil || inp.Op != "change" || inp.V != 2 || len(inp.Items) != 1 || inp.ProtectedConfirmed {
		t.Fatalf("input %s: %+v %v", got[0].Input, inp, err)
	}

	// An agent that lists only the reads is sent no change, and a prepare is held from it too.
	old := r.device(r.hq, "PC-V1", "windows")
	if _, err := r.svc.Poll(r.ctx, old, registryAccepts); err != nil {
		t.Fatal(err)
	}
	in2 := in
	in2.DeviceID = old
	_, err = r.svc.CreateRegistryChange(r.ctx, r.tech, in2)
	fieldErr(t, err, "deviceIds", "PC-V1's agent cannot change the registry")
	_, err = r.svc.CreateRegistryQuery(r.ctx, r.tech, RegistryQueryInput{DeviceID: old, Op: "prepare", Hive: "HKLM", Path: path})
	fieldErr(t, err, "deviceIds", "PC-V1's agent cannot edit the registry")

	// Items are checked as the agent will check them.
	bad := map[string]RegistryItemIn{
		"a rename":         {Action: "rename", Path: path},
		"no value":         {Action: agentproto.ActSetValue, Path: path, Name: sPtr("x"), Type: 4},
		"two fields":       {Action: agentproto.ActSetValue, Path: path, Name: sPtr("x"), Type: 4, Value: &RegistryValueIn{Number: u32(1), Text: sPtr("1")}},
		"a type not set":   {Action: agentproto.ActSetValue, Path: path, Name: sPtr("x"), Type: 6, Value: &RegistryValueIn{Base64: sPtr("AA==")}},
		"text with a NUL":  {Action: agentproto.ActSetValue, Path: path, Name: sPtr("x"), Type: 1, Value: &RegistryValueIn{Text: sPtr("a\x00b")}},
		"an empty item":    {Action: agentproto.ActSetValue, Path: path, Name: sPtr("x"), Type: 7, Value: &RegistryValueIn{Items: []string{"a", ""}}},
		"a bad QWORD":      {Action: agentproto.ActSetValue, Path: path, Name: sPtr("x"), Type: 11, Value: &RegistryValueIn{Decimal: "-1"}},
		"a value on a key": {Action: agentproto.ActCreateKey, Path: path, Value: &RegistryValueIn{Number: u32(1)}},
		"a root":           {Action: agentproto.ActDeleteKey, Path: []string{}},
		"a dot":            {Action: agentproto.ActCreateKey, Path: []string{"a", ".."}},
	}
	for name, it := range bad {
		if _, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{it}}); !isInvalid(err) {
			t.Errorf("%s: %v", name, err)
		}
	}

	// Refused paths are refused and recorded; the agent is never asked.
	for _, p := range [][]string{{"SAM", "SAM"}, {"SOFTWARE", "EasyRMM"}} {
		_, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{dwordItem(p, "x", 1)}})
		fieldErr(t, err, "path", "Refused by EasyRMM")
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.refused'`); n != "1" {
		t.Errorf("%s refusal records within the bound, want 1", n)
	}
	if n := r.str(`SELECT count(*)::text FROM jobs WHERE kind = 'registry_change'`); n != "1" {
		t.Errorf("%s change jobs, want 1", n)
	}

	// A protected key needs step-up and the device's name.
	run2Path := []string{"SOFTWARE", "Microsoft", "Windows", "CurrentVersion", "Run"}
	prot := RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{{Action: agentproto.ActSetValue, Path: run2Path, Name: sPtr("Updater"), Type: 1, Value: &RegistryValueIn{Text: sPtr(`C:\Tools\up.exe`)}}}}
	_, err = r.svc.CreateRegistryChange(r.ctx, r.tech, prot)
	fieldErr(t, err, "confirmName", "Step-up is not available")
	r.svc.SetStepUp(stepUpStub{err: errors.New("step-up required")})
	if _, err = r.svc.CreateRegistryChange(r.ctx, r.tech, prot); err == nil || err.Error() != "step-up required" {
		t.Fatalf("without a step-up: %v", err)
	}
	r.svc.SetStepUp(stepUpStub{})
	_, err = r.svc.CreateRegistryChange(r.ctx, r.tech, prot)
	fieldErr(t, err, "confirmName", "Type the device's name, PC-12")
	prot.ConfirmName = "pc-12"
	pr, err := r.svc.CreateRegistryChange(r.ctx, r.tech, prot)
	if err != nil {
		t.Fatal(err)
	}
	if !pr.Protected {
		t.Error("the run does not say it is protected")
	}
	d = r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.change' ORDER BY id DESC LIMIT 1`)
	if !strings.Contains(d, `up.exe`) || !strings.Contains(d, `"steppedUp": true`) {
		t.Errorf("a protected change records its string data and the step-up: %s", d)
	}
	if in := r.str(`SELECT job_input::text FROM easyrmm_job_run_input_system($1)`, pr.RunID); !strings.Contains(in, `"protectedConfirmed": true`) {
		t.Errorf("the signed input of a confirmed protected change lacks protectedConfirmed: %s", in)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.change' AND details::text LIKE '%hunter%'`); n != "0" {
		t.Errorf("secrets in records: %s", n)
	}
	r.svc.SetStepUp(nil)
}

func changeLines(inp agentproto.RegistryInput, backups []agentproto.RegBackup, outcomes []agentproto.RegOutcome) []string {
	out := []string{line(agentproto.RegBegin{T: "begin", V: 1, Op: "change", Hive: inp.Hive, View: inp.View, Path: []string{}, Rules: 1, AgentVersion: "1.5.0", Arch: "x64"})}
	for _, o := range outcomes {
		for _, b := range backups {
			if b.I == o.I {
				b.T = "backup"
				out = append(out, line(b))
			}
		}
		o.T = "outcome"
		out = append(out, line(o))
	}
	return append(out, line(agentproto.RegEnd{T: "end", Complete: true, ElapsedMS: 5}))
}

// TestRegistryChangeResultAndUndo: the result is checked against the input,
// kept, recorded with before and after, and put back by an undo that expects
// the state the change left.
func TestRegistryChangeResultAndUndo(t *testing.T) {
	r := writeFixture(t)
	r.svc.SetStepUp(stepUpStub{})
	defer r.svc.SetStepUp(nil)
	app := []string{"SOFTWARE", "Vendor", "App"}
	old, neu := dwordBytes(1), dwordBytes(5)
	items := []RegistryItemIn{
		dwordItem(app, "Level", 5),
		{Action: agentproto.ActCreateKey, Path: append(append([]string{}, app...), "Sub")},
		{Action: agentproto.ActSetValue, Path: app, Name: sPtr("ApiToken"), Type: 1, Value: &RegistryValueIn{Text: sPtr("new-secret-marker")}},
		{Action: agentproto.ActDeleteValue, Path: app, Name: sPtr("Gone")},
	}
	run, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: items})
	if err != nil {
		t.Fatal(err)
	}
	got := r.deliver()
	inp, _ := agentproto.DecodeRegistryInput(got[0].Input)
	goneData := []byte{'a', 0, 0, 0}
	backups := []agentproto.RegBackup{
		{I: 0, Action: "set_value", Path: app, Name: sPtr("Level"), Existed: true, Type: 4, Size: 4, Data: b64s(old)},
		{I: 1, Action: "create_key", Path: append(append([]string{}, app...), "Sub")},
		// A masked value's backup carries its data: the server moves it into the
		// masked store and keeps a reference (an agent that did not mark it
		// masked is masked here too).
		{I: 2, Action: "set_value", Path: app, Name: sPtr("ApiToken"), Existed: true, Type: 1, Size: 36, Data: b64s(utf16z("old-secret-marker"))},
		{I: 3, Action: "delete_value", Path: app, Name: sPtr("Gone"), Existed: true, Type: 3, Size: 4, Data: b64s(goneData)},
	}
	outcomes := []agentproto.RegOutcome{
		{I: 0, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 4, Size: 4, Data: b64s(neu), SHA256: agentproto.DataSHA256(neu)}},
		{I: 1, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true}},
		{I: 2, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 1, Size: 4, Data: b64s([]byte("new-secret-marker"))}},
		{I: 3, OK: false, Code: "not_found", Message: "The value is not there."},
	}
	// A result that is not for this input is not kept.
	badLines := changeLines(inp, backups[:2], []agentproto.RegOutcome{{I: 9, OK: false, Code: "failed"}})
	r.answer(run.RunID, agentproto.RunSucceeded, badLines, nil)
	if st := r.str(`SELECT status FROM job_runs WHERE id = $1`, run.RunID); st != "failed" {
		t.Fatalf("a result for no item was kept: %s", st)
	}
	if n := r.str(`SELECT count(*)::text FROM registry_changes`); n != "0" {
		t.Fatalf("%s rows from a bad result", n)
	}

	run, err = r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: items})
	if err != nil {
		t.Fatal(err)
	}
	r.deliver()
	// An item changed with no backup fails the run too.
	r.answer(run.RunID, agentproto.RunSucceeded, changeLines(inp, backups[:1], outcomes[:2]), nil)
	if st := r.str(`SELECT status FROM job_runs WHERE id = $1`, run.RunID); st != "failed" {
		t.Fatalf("an item changed with no backup was kept: %s", st)
	}

	run, err = r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: items})
	if err != nil {
		t.Fatal(err)
	}
	r.deliver()
	r.answer(run.RunID, agentproto.RunSucceeded, changeLines(inp, backups, outcomes), nil)

	// One row per item, no data.
	if n := r.str(`SELECT count(*)::text FROM registry_changes WHERE run_id = $1`, run.RunID); n != "4" {
		t.Fatalf("%s rows, want 4", n)
	}
	if v := r.str(`SELECT before_type||'/'||before_size||'>'||after_type||'/'||after_size FROM registry_changes WHERE run_id = $1 AND item_index = 0`, run.RunID); v != "4/4>4/4" {
		t.Errorf("sizes and types: %s", v)
	}
	// The result record: before and after numbers; never the masked data.
	d := r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.change_result'`)
	if !strings.Contains(d, `"outcome": "changed"`) || !strings.Contains(d, `"outcome": "not_found"`) || !strings.Contains(d, `"number": "1"`) || !strings.Contains(d, `"number": "5"`) {
		t.Errorf("before and after are in the record: %s", d)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE details::text LIKE '%secret-marker%'`); n != "0" {
		t.Errorf("masked data in %s records", n)
	}
	if st := r.str(`SELECT outcome FROM audit_log WHERE action = 'registry.change_result'`); st != "failure" {
		t.Errorf("a change with an item that was not made is recorded as a failure, not %s", st)
	}

	// The stored result has the masked data dropped, and the read is recorded.
	view, err := r.svc.ReadRegistryResult(r.ctx, r.tech, run.RunID)
	if err != nil {
		t.Fatal(err)
	}
	if len(view.Backups) != 4 || len(view.Outcomes) != 4 {
		t.Fatalf("view %+v", view)
	}
	for _, b := range view.Backups {
		if b.Name != nil && *b.Name == "ApiToken" && (b.Data != "" || !b.Masked || b.Ref == "") {
			t.Errorf("a masked backup keeps data, or has no reference: %+v", b)
		}
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.change_view'`); n != "1" {
		t.Errorf("%s change_view records, want 1", n)
	}
	// Reading a change's result needs registry.view and job.view_sensitive.
	if _, err := r.svc.ReadRegistryResult(r.ctx, r.reader, run.RunID); err == nil {
		t.Error("a read-only user read a change")
	}

	// The list of changes, with undo offered only to a holder of registry.edit.
	rows, err := r.svc.ListRegistryChanges(r.ctx, r.tech, r.pc, 50)
	if err != nil || len(rows) != 4 {
		t.Fatalf("%d rows, %v", len(rows), err)
	}
	for _, g := range rows {
		if g.CanUndo != g.OK {
			t.Errorf("item %d: canUndo %v for ok %v", g.Item, g.CanUndo, g.OK)
		}
	}
	forbidden(t, func() error { _, err := r.svc.ListRegistryChanges(r.ctx, r.reader, r.pc, 50); return err }())

	// The masked data is in the store, not in the result, the input or any record.
	if n := r.ownerStr(`SELECT count(*)::text FROM registry_masked_values WHERE run_id = $1 AND value_name = 'ApiToken' AND data = $2`, run.RunID, utf16z("old-secret-marker")); n != "1" {
		t.Errorf("the masked backup is in the store %s times", n)
	}
	if n := r.ownerStr(`SELECT count(*)::text FROM job_runs WHERE id = $1 AND result::text LIKE '%secret%'`, run.RunID); n != "0" {
		t.Errorf("masked data in the result: %s", n)
	}
	// Undoing a change with a masked value needs step-up, and the undo's stored
	// input holds a reference, never the data; the delivery puts the data in.
	r.svc.SetStepUp(stepUpStub{err: errors.New("step up required")})
	if _, err := r.svc.CreateRegistryUndo(r.ctx, r.tech, run.RunID, true, ""); err == nil {
		t.Fatal("an undo of a masked value without step-up")
	}
	r.svc.SetStepUp(stepUpStub{})
	if _, err := r.svc.CreateRegistryUndo(r.ctx, r.tech, run.RunID, true, ""); err != nil {
		t.Fatalf("undo with a masked value: %v", err)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.change' AND details::text LIKE '%secret-marker%'`); n != "0" {
		t.Errorf("masked data in the record of the undo: %s", n)
	}
	if n := r.ownerStr(`SELECT count(*)::text FROM job_inputs WHERE input::text LIKE '%dataRef%' AND input::text LIKE '%undoes%'`); n != "1" {
		t.Errorf("the undo's stored input holds the reference: %s", n)
	}
	for _, p := range r.deliver() {
		if in, err := agentproto.DecodeRegistryInput(p.Input); err == nil && in.Undoes == run.RunID.String() {
			var got string
			for _, it := range in.Items {
				if it.Name != nil && *it.Name == "ApiToken" {
					got = it.Data
				}
			}
			if got != b64s(utf16z("old-secret-marker")) || in.Unresolved() {
				t.Errorf("the delivered undo: %+v", in)
			}
		}
	}
	// The device's change lock: that undo is done with, so the next change is sent.
	r.exec(`UPDATE job_runs SET status = 'failed', error = 'test', finished_at = now() WHERE status = 'sent'`)

	// Without the masked item the undo works, and it expects what the change left.
	run2, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: items[:2]})
	if err != nil {
		t.Fatal(err)
	}
	r.deliver()
	r.answer(run2.RunID, agentproto.RunSucceeded, changeLines(inp, backups[:2], outcomes[:2]), nil)
	if _, err := r.svc.CreateRegistryUndo(r.ctx, r.other, run2.RunID, false, ""); err != nil {
		t.Fatalf("undo: %v", err)
	}
	if _, err := r.svc.CreateRegistryUndo(r.ctx, r.reader, run2.RunID, false, ""); err == nil {
		t.Error("a read-only user undid a change")
	}
	undoJob := r.str(`SELECT id::text FROM jobs WHERE kind = 'registry_change' ORDER BY created_at DESC LIMIT 1`)
	_ = undoJob
	var undo agentproto.RegistryInput
	for _, p := range r.deliver() {
		if in, err := agentproto.DecodeRegistryInput(p.Input); err == nil && in.Undoes == run2.RunID.String() {
			undo = in
		}
	}
	if len(undo.Items) != 2 || undo.Items[0].Action != agentproto.ActRemoveCreate || undo.Items[1].Action != agentproto.ActSetValue ||
		undo.Items[1].Expect == nil || undo.Items[1].Expect.SHA256 != agentproto.DataSHA256(neu) || undo.Items[1].Data != b64s(old) {
		t.Fatalf("the undo: %+v", undo)
	}
	if d := r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.change' ORDER BY id DESC LIMIT 1`); !strings.Contains(d, `"undoes": "`+run2.RunID.String()) {
		t.Errorf("the record of an undo names the change: %s", d)
	}
	// An undo that was made is recorded, and the change is no longer undoable.
	undoRun := r.id(`SELECT r.id FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE j.kind = 'registry_change' ORDER BY r.created_at DESC LIMIT 1`)
	r.answer(undoRun, agentproto.RunSucceeded, changeLines(undo,
		[]agentproto.RegBackup{{I: 0, Action: "remove_created_key", Path: undo.Items[0].Path, Existed: true}, {I: 1, Action: "set_value", Path: app, Name: sPtr("Level"), Existed: true, Type: 4, Size: 4, Data: b64s(neu)}},
		[]agentproto.RegOutcome{{I: 0, OK: true, Code: "changed", After: &agentproto.RegAfter{}}, {I: 1, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 4, Size: 4, Data: b64s(old), SHA256: agentproto.DataSHA256(old)}}}), nil)
	_, err = r.svc.CreateRegistryUndo(r.ctx, r.tech, run2.RunID, false, "")
	if e, ok := apperr.As(err); !ok || e.Code != "already_undone" {
		t.Errorf("a second undo: %v", err)
	}
	// "Undo anyway" carries no expectation.
	if _, err := r.svc.CreateRegistryUndo(r.ctx, r.tech, run2.RunID, true, ""); err != nil {
		t.Fatal(err)
	}
	for _, p := range r.deliver() {
		if in, err := agentproto.DecodeRegistryInput(p.Input); err == nil && in.Undoes != "" {
			for _, it := range in.Items {
				if it.Expect != nil {
					t.Errorf("undo anyway still expects: %+v", it)
				}
			}
		}
	}
	// The removed data cannot be undone from.
	r.exec(`UPDATE job_runs SET result = NULL, result_stored_at = NULL, result_removed_at = now() WHERE id = $1`, run2.RunID)
	_, err = r.svc.CreateRegistryUndo(r.ctx, r.tech, run2.RunID, true, "")
	if e, ok := apperr.As(err); !ok || e.Code != "undo_unavailable" {
		t.Errorf("undo after the data was removed: %v", err)
	}
}

// TestRegistryPrepareAndTheChangeLock: a prepare is read by the asker; a
// change waits for the change before it and for a hardening apply, and reads
// never wait.
func TestRegistryPrepareAndTheChangeLock(t *testing.T) {
	r := writeFixture(t)
	path := []string{"SOFTWARE", "Vendor", "App"}
	prep := r.ask(RegistryQueryInput{Op: "prepare", Hive: "HKLM", Path: path, ValueName: sPtr("Level")})
	if k := r.str(`SELECT array_to_string(requires, ',') FROM jobs WHERE id = $1`, prep.JobID); k != "job.structured,builtin.registry.v1,builtin.registry.v2" {
		t.Errorf("a prepare needs the write version: %s", k)
	}
	got := r.deliver()
	if len(got) != 1 {
		t.Fatalf("%d delivered", len(got))
	}
	in, err := agentproto.DecodeRegistryInput(got[0].Input)
	if err != nil || in.Op != "prepare" || in.V != 2 {
		t.Fatalf("%+v %v", in, err)
	}
	lines := []string{
		line(agentproto.RegBegin{T: "begin", V: 1, Op: "prepare", Hive: "HKLM", View: "64", Path: path, Rules: 1, AgentVersion: "1.5.0", Arch: "x64"}),
		line(agentproto.RegPrep{T: "prep", Exists: true, Type: 4, Size: 4, SHA256: agentproto.DataSHA256(dwordBytes(1)), LastWrite: "2026-11-01T00:00:00Z"}),
		line(agentproto.RegEnd{T: "end", Complete: true}),
	}
	r.answer(prep.RunID, agentproto.RunSucceeded, lines, nil)
	view, err := r.svc.ReadRegistryResult(r.ctx, r.tech, prep.RunID)
	if err != nil || view.Prep == nil || !view.Prep.Exists || view.Prep.SHA256 == "" {
		t.Fatalf("%+v %v", view, err)
	}
	if _, err := r.svc.ReadRegistryResult(r.ctx, r.other, prep.RunID); err == nil {
		t.Error("another person read a prepare")
	}
	// A prepare with a change line in it is not kept.
	p2 := r.ask(RegistryQueryInput{Op: "prepare", Hive: "HKLM", Path: path})
	r.deliver()
	r.answer(p2.RunID, agentproto.RunSucceeded, append(lines[:2:2], line(agentproto.RegOutcome{T: "outcome", I: 0, OK: true, Code: "changed"}), lines[2]), nil)
	if st := r.str(`SELECT status FROM job_runs WHERE id = $1`, p2.RunID); st != "failed" {
		t.Errorf("a prepare with an outcome: %s", st)
	}

	// The change lock: two changes are delivered one at a time.
	first, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{dwordItem(path, "A", 1)}})
	if err != nil {
		t.Fatal(err)
	}
	second, err := r.svc.CreateRegistryChange(r.ctx, r.other, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{dwordItem(path, "B", 2)}})
	if err != nil {
		t.Fatal(err)
	}
	got = r.deliver()
	if len(got) != 1 || !strings.Contains(string(got[0].Input), `"A"`) {
		t.Fatalf("the first change goes first, alone: %d", len(got))
	}
	// A read is not held behind a change.
	rd := r.ask(RegistryQueryInput{Op: "list", Hive: "HKLM", Path: path})
	got = r.deliver()
	if len(got) != 1 {
		t.Fatalf("a read waited for a change: %d delivered", len(got))
	}
	_ = rd
	// When the first ends, the second is sent.
	if _, err := r.svc.Start(r.ctx, r.pc, first.RunID); err != nil {
		t.Fatal(err)
	}
	if got = r.deliver(); len(got) != 0 {
		t.Fatalf("the second change was sent while the first runs: %d", len(got))
	}
	r.exec(`UPDATE job_runs SET status = 'succeeded', finished_at = now() WHERE id = $1`, first.RunID)
	got = r.deliver()
	if len(got) != 1 || !strings.Contains(string(got[0].Input), `"B"`) {
		t.Fatalf("the second change after the first: %d", len(got))
	}
	_ = second

	// At most three changes wait on one device.
	for i := 0; i < 2; i++ {
		if _, err := r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{dwordItem(path, "C", 3)}}); err != nil {
			t.Fatal(err)
		}
	}
	_, err = r.svc.CreateRegistryChange(r.ctx, r.tech, RegistryChangeInput{DeviceID: r.pc, Hive: "HKLM", Items: []RegistryItemIn{dwordItem(path, "D", 4)}})
	if e, ok := apperr.As(err); !ok || e.Code != "changes_open" {
		t.Errorf("a fourth open change: %v", err)
	}
}

// utf16z is text as a REG_SZ holds it: UTF-16 little endian with its NUL.
func utf16z(s string) []byte {
	var out []byte
	for _, c := range s {
		out = append(out, byte(c), byte(c>>8))
	}
	return append(out, 0, 0)
}

// ownerStr reads with the owner's role, which can read the masked store's data.
func (r *registryFixture) ownerStr(sql string, args ...any) string {
	r.t.Helper()
	c, err := pgx.Connect(r.ctx, r.super)
	if err != nil {
		r.t.Fatal(err)
	}
	defer func() { _ = c.Close(r.ctx) }()
	var s string
	if err := c.QueryRow(r.ctx, sql, args...).Scan(&s); err != nil {
		r.t.Fatal(err)
	}
	return s
}
