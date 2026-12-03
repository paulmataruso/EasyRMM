//go:build integration

package jobs

import (
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

const importFile = "Windows Registry Editor Version 5.00\n\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\Vendor\\App]\n\"Level\"=dword:00000003\n\"Name\"=\"hunter2-marker\"\n\"Gone\"=-\n\n[-HKEY_LOCAL_MACHINE\\SOFTWARE\\Vendor\\Old]\n"

func importIn(r *registryFixture, file string) RegistryImportInput {
	return RegistryImportInput{DeviceID: r.pc, File: base64.StdEncoding.EncodeToString([]byte(file))}
}

// TestRegistryImport: who may import, the preview that touches nothing, the
// refusals and protected keys, the one change that follows, its record with
// counts and paths and never data, and an undo that skips what changed
// nothing.
func TestRegistryImport(t *testing.T) {
	r := writeFixture(t)

	pv, err := r.svc.PreviewRegistryImport(r.ctx, r.tech, importIn(r, importFile))
	if err != nil {
		t.Fatal(err)
	}
	if pv.Hive != "HKLM" || pv.ValuesSet != 2 || pv.ValuesDeleted != 1 || pv.KeysDeleted != 1 || pv.KeysEnsured != 3 || pv.Operations != 7 || len(pv.Protected) != 0 || pv.More != 0 {
		t.Fatalf("%+v", pv)
	}
	if n := r.str(`SELECT count(*)::text FROM jobs WHERE kind = 'registry_change'`); n != "0" {
		t.Errorf("a preview made %s jobs", n)
	}
	// Who may.
	_, err = r.svc.PreviewRegistryImport(r.ctx, r.reader, importIn(r, importFile))
	forbidden(t, err)
	_, err = r.svc.CreateRegistryImport(r.ctx, r.reader, importIn(r, importFile))
	fieldErr(t, err, "deviceIds", "You cannot change the registry on PC-12")
	// A file that names a refused key, an unreadable file, and a protected key.
	_, err = r.svc.PreviewRegistryImport(r.ctx, r.tech, importIn(r, "Windows Registry Editor Version 5.00\n[HKEY_LOCAL_MACHINE\\SAM\\SAM]\n\"a\"=dword:00000001\n"))
	fieldErr(t, err, "file", "refuses")
	_, err = r.svc.PreviewRegistryImport(r.ctx, r.tech, importIn(r, "nonsense"))
	fieldErr(t, err, "file", "starts with")
	_, err = r.svc.PreviewRegistryImport(r.ctx, r.tech, RegistryImportInput{DeviceID: r.pc, File: "***"})
	fieldErr(t, err, "file", "base64")
	prot := "Windows Registry Editor Version 5.00\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\Microsoft\\Windows\\CurrentVersion\\Run]\n\"Updater\"=\"C:\\\\up.exe\"\n"
	pp, err := r.svc.PreviewRegistryImport(r.ctx, r.tech, importIn(r, prot))
	if err != nil || len(pp.Protected) != 1 {
		t.Fatalf("%+v %v", pp, err)
	}
	_, err = r.svc.CreateRegistryImport(r.ctx, r.tech, importIn(r, prot))
	fieldErr(t, err, "confirmName", "Step-up is not available")

	// The import is one change that stops at the first failure.
	run, err := r.svc.CreateRegistryImport(r.ctx, r.tech, importIn(r, importFile))
	if err != nil {
		t.Fatal(err)
	}
	inp := r.str(`SELECT job_input::text FROM easyrmm_job_run_input_system($1)`, run.RunID)
	if !strings.Contains(inp, `"stopOnError": true`) || !strings.Contains(inp, `"ensure": true`) {
		t.Errorf("input: %s", inp)
	}
	// One record, registry.import, with counts and the first paths and no data.
	d := r.str(`SELECT details::text FROM audit_log WHERE action = 'registry.import'`)
	for _, want := range []string{`"operation": "import"`, `"valuesSet": 2`, `"valuesDeleted": 1`, `"keysDeleted": 1`, `"fileBytes"`, `Vendor\\App`} {
		if !strings.Contains(d, want) {
			t.Errorf("the record lacks %s: %s", want, d)
		}
	}
	if strings.Contains(d, "hunter2-marker") || strings.Contains(d, "Level") {
		t.Errorf("data in the record: %s", d)
	}
	if n := r.str(`SELECT count(*)::text FROM audit_log WHERE action = 'registry.change'`); n != "0" {
		t.Errorf("an import is recorded as registry.import, not %s registry.change records", n)
	}

	// The agent made some, found some already there, and stopped.
	r.deliver()
	var got agentproto.RegistryInput
	if err := json.Unmarshal([]byte(inp), &got); err != nil {
		t.Fatal(err)
	}
	backups := []agentproto.RegBackup{
		{I: 2, Action: "create_key", Path: got.Items[2].Path},
		{I: 3, Action: "set_value", Path: got.Items[3].Path, Name: got.Items[3].Name},
	}
	outcomes := []agentproto.RegOutcome{
		{I: 0, OK: true, Code: "unchanged", After: &agentproto.RegAfter{Existed: true}},
		{I: 1, OK: true, Code: "unchanged", After: &agentproto.RegAfter{Existed: true}},
		{I: 2, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true}},
		{I: 3, OK: true, Code: "changed", After: &agentproto.RegAfter{Existed: true, Type: 4, Size: 4, Data: b64s(dwordBytes(3)), SHA256: agentproto.DataSHA256(dwordBytes(3))}},
		{I: 4, OK: false, Code: "access_denied", Message: "Windows denied the change. Nothing was forced."},
		{I: 5, OK: false, Code: "skipped"},
		{I: 6, OK: false, Code: "skipped"},
	}
	r.answer(run.RunID, agentproto.RunSucceeded, changeLines(got, backups, outcomes), nil)
	if n := r.str(`SELECT count(*)::text FROM registry_changes WHERE run_id = $1`, run.RunID); n != "7" {
		t.Fatalf("%s rows", n)
	}
	// Undoing it puts back what was made, and nothing for what was unchanged or skipped.
	if _, err := r.svc.CreateRegistryUndo(r.ctx, r.tech, run.RunID, false, ""); err != nil {
		t.Fatalf("undo: %v", err)
	}
	var undo agentproto.RegistryInput
	if err := json.Unmarshal([]byte(r.str(`SELECT job_input::text FROM easyrmm_job_run_input_system($1)`, r.id(`SELECT r.id FROM job_runs r JOIN jobs j ON j.id = r.job_id WHERE j.kind = 'registry_change' ORDER BY r.created_at DESC LIMIT 1`))), &undo); err != nil {
		t.Fatal(err)
	}
	if len(undo.Items) != 2 || undo.Items[0].Action != agentproto.ActDeleteValue || undo.Items[1].Action != agentproto.ActRemoveCreate || undo.StopOnError {
		t.Fatalf("the undo: %+v", undo.Items)
	}
	rows, err := r.svc.ListRegistryChanges(r.ctx, r.tech, r.pc, 50)
	if err != nil {
		t.Fatal(err)
	}
	for _, g := range rows {
		if g.Code == "unchanged" && g.CanUndo {
			t.Errorf("an unchanged item offers undo: %+v", g)
		}
	}
}
