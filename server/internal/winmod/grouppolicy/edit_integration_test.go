//go:build integration

package grouppolicy_test

import (
	"bytes"
	"compress/gzip"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/secedit"
	. "github.com/paulmataruso/easyrmm/server/internal/winmod/grouppolicy" //nolint:revive // the tests read as the package's own
)

const editInf = "[Unicode]\r\nUnicode=yes\r\n[System Access]\r\nMinimumPasswordLength = 7\r\nPasswordComplexity = 1\r\n[Version]\r\nsignature=\"$CHICAGO$\"\r\nRevision=1\r\n"

func gz64(b []byte) string {
	var buf bytes.Buffer
	w := gzip.NewWriter(&buf)
	_, _ = w.Write(b)
	_ = w.Close()
	return base64.StdEncoding.EncodeToString(buf.Bytes())
}

func readOutput(area string, files map[string][]byte) string {
	var rows []map[string]any
	for p, b := range files {
		s := sha256.Sum256(b)
		rows = append(rows, map[string]any{"path": p, "size": len(b), "sha256": hex.EncodeToString(s[:]), "gz": gz64(b)})
	}
	data, _ := json.Marshal(map[string]any{
		"gpoId": gpoID, "area": area, "versions": map[string]any{"computer": map[string]int{"directory": 3, "sysvol": 3}, "user": map[string]int{"directory": 0, "sysvol": 0}},
		"files": rows, "tooLarge": false,
	})
	return `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":` + string(data) + `,"error":null}` + "\n"
}

// An edit of the Security Settings, end to end through the server: read the files, show the model, plan the change, send it in pieces, run
// it through the gates, and find the diff and the verdict in the audit row. The controller's answers are recorded by hand (the script
// has not run on a domain: Backup-GPO and Import-GPO are changes there).
func TestSecurityEditThroughBackupAndImport(t *testing.T) {
	f := newFx(t)
	f.known(f.dev, gpoID)
	if _, err := f.svc.EditModel(f.ctx, f.tech, f.dev, gpoID, AreaSecurity); code(err) != "not_read" {
		t.Fatalf("a model before the read: %v", err)
	}
	run, err := f.run(f.tech, f.dev, "backup_read", `{"id":"`+gpoID+`","area":"security"}`, "")
	if err != nil {
		t.Fatalf("a Technician reading the files: %v", err)
	}
	if _, err := f.run(f.ro, f.dev, "backup_read", `{"id":"`+gpoID+`","area":"security"}`, ""); err == nil {
		t.Error("Read-Only read a GPO's files")
	}
	f.finish(f.dev, run, readOutput("security", map[string][]byte{"Machine/Microsoft/Windows NT/SecEdit/GptTmpl.inf": secedit.Encode(editInf, secedit.UTF16LE)}))
	m, err := f.svc.EditModel(f.ctx, f.tech, f.dev, gpoID, AreaSecurity)
	if err != nil {
		t.Fatal(err)
	}
	model, _ := json.Marshal(m)
	if !strings.Contains(string(model), `"id":"MinimumPasswordLength"`) || !strings.Contains(string(model), `"value":7`) {
		t.Fatalf("model: %.300s", model)
	}
	req := EditRequest{GPOID: gpoID, Area: AreaSecurity, Security: &SecurityEdit{Settings: []secedit.Op{{ID: "MinimumPasswordLength", Value: 14}}}}
	if _, err := f.svc.PlanEdit(f.ctx, f.tech, f.dev, req); err == nil {
		t.Error("a Technician planned a change")
	}
	if _, err := f.svc.PlanEdit(f.ctx, f.admin, f.otherDev, req); err == nil {
		t.Error("another organization's controller")
	}
	plan, err := f.svc.PlanEdit(f.ctx, f.admin, f.dev, req)
	if err != nil {
		t.Fatal(err)
	}
	if plan.Parts != 1 || plan.Versions.Computer.Directory != 3 || len(plan.Diff) != 2 {
		t.Fatalf("plan: %+v", plan)
	}
	bad := req
	bad.Security = &SecurityEdit{Settings: []secedit.Op{{ID: "MinimumPasswordLength", Value: 7}}}
	if _, err := f.svc.PlanEdit(f.ctx, f.admin, f.dev, bad); err == nil {
		t.Error("a change that changes nothing")
	}
	chunk, err := f.svc.EditChunk(f.ctx, f.admin, f.dev, plan.TransferID, 0)
	if err != nil || chunk.Count != 1 {
		t.Fatalf("chunk: %v", err)
	}
	if raw, _ := base64.StdEncoding.DecodeString(chunk.Chunk); hexSum(raw) != plan.ZipSHA256 {
		t.Error("the chunk is not the planned zip")
	}
	if _, err := f.svc.EditChunk(f.ctx, f.tech, f.dev, plan.TransferID, 0); err == nil {
		t.Error("a Technician read a planned edit")
	}
	if _, err := f.svc.EditChunk(f.ctx, f.admin, f.otherDev, plan.TransferID, 0); err == nil {
		t.Error("another organization's controller read it")
	}

	// Only a planned edit is sent to the controller or imported.
	stage := `{"transferId":"` + plan.TransferID.String() + `","index":0,"count":1,"chunk":"` + chunk.Chunk + `"}`
	if _, err := f.run(f.admin, f.dev, "edit_stage", strings.Replace(stage, plan.TransferID.String(), uuid.NewString(), 1), ""); code(err) != "invalid" && err == nil {
		t.Error("an edit the server never planned was staged")
	}
	if r, err := f.run(f.admin, f.dev, "edit_stage", stage, ""); err != nil {
		var ae *apperr.Error
		if errors.As(err, &ae) {
			t.Logf("fields: %v", ae.Fields)
		}
		t.Fatal(err)
	} else {
		f.finish(f.dev, r, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"index":0,"count":1},"error":null}`+"\n")
	}
	apply := func(id, sum string) string {
		return `{"id":"` + id + `","area":"security","transferId":"` + plan.TransferID.String() + `","parts":1,"zipSha256":"` + sum + `","expectComputerVersion":3,"expectUserVersion":0,` + why + `}`
	}
	if _, err := f.run(f.tech, f.dev, "backup_edit", apply(gpoID, plan.ZipSHA256), ""); err == nil {
		t.Error("a Technician ran an edit")
	}
	if _, err := f.run(f.admin, f.dev, "backup_edit", apply(gpoID, strings.Repeat("a", 64)), ""); err == nil {
		t.Error("an edit with another hash than the plan's")
	}
	if _, err := f.run(f.admin, f.dev, "backup_edit", apply("8f2c1b3a-5d4e-4a7b-9c1d-000000000000", plan.ZipSHA256), ""); err == nil {
		t.Error("the plan of one GPO applied to another")
	}
	dp := `{"id":"` + DefaultDomainPolicyID + `","area":"security","transferId":"` + plan.TransferID.String() + `","parts":1,"zipSha256":"` + plan.ZipSHA256 + `",` + why + `,"confirmName":"Default Domain Policy"}`
	if _, err := f.run(f.admin, f.dev, "backup_edit", dp, ""); err == nil {
		t.Error("the plan of a GPO applied to a Default policy")
	}

	r, err := f.run(f.admin, f.dev, "backup_edit", apply(gpoID, plan.ZipSHA256), "")
	if err != nil {
		t.Fatal(err)
	}
	zipRaw := zipBytes(2800)
	zs := sha256.Sum256(zipRaw)
	bid := uuid.NewString()
	f.finish(f.dev, r, `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"Changed the security settings of A.","before":{"Machine/Microsoft/Windows NT/SecEdit/GptTmpl.inf":"abc123abc123"},`+
		`"after":{"Machine/Microsoft/Windows NT/SecEdit/GptTmpl.inf":"def456def456"},"gpoId":"`+gpoID+`","gpoName":"A",`+
		`"backup":{"backupId":"`+bid+`","domain":"corp.example","gpoId":"`+gpoID+`","gpoName":"A","size":2800,"sha256":"`+hex.EncodeToString(zs[:])+`","computer":{"directory":3,"sysvol":3},"user":{"directory":0,"sysvol":0},"zip":"`+base64.StdEncoding.EncodeToString(zipRaw)+`"},`+
		`"versionBefore":{"computer":{"directory":3,"sysvol":3},"user":{"directory":0,"sysvol":0}},"versionAfter":{"computer":{"directory":4,"sysvol":4},"user":{"directory":0,"sysvol":0}},`+
		`"verified":false,"notes":["The domain did not keep the change as it was written."]},"error":null}`+"\n")
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.group_policy.backup_edit.change' AND details->>'verified' = 'false' AND details->>'planDiff' LIKE '%MinimumPasswordLength = 14%' AND details->'notes'->>0 LIKE 'The domain did not keep%'`); n != 1 {
		t.Errorf("the edit's audit row: %d", n)
	}
	if n := f.count(`SELECT count(*) FROM gpo_backups WHERE gpo_id = $1 AND action = 'group_policy.backup_edit'`, gpoID); n != 1 {
		t.Errorf("the backup before the edit: %d", n)
	}
}

func TestAuditAndScriptsModelsThroughTheServer(t *testing.T) {
	f := newFx(t)
	f.known(f.dev, gpoID)
	files := map[string][]byte{
		"Machine/Microsoft/Windows NT/Audit/audit.csv": []byte("Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting,Setting Value\r\n,System,Audit Logon,{0CCE9215-69AE-11D9-BED3-505054503030},Success,,1\r\n"),
		"Machine/Scripts/scripts.ini":                  secedit.Encode("[Startup]\r\n0CmdLine=a.cmd\r\n0Parameters=\r\n", secedit.UTF16LE),
		"Machine/Scripts/Startup/a.cmd":                []byte("@echo a\r\n"),
	}
	for _, area := range []string{"audit", "scripts"} {
		run, err := f.run(f.admin, f.dev, "backup_read", `{"id":"`+gpoID+`","area":"`+area+`"}`, "")
		if err != nil {
			t.Fatal(err)
		}
		f.finish(f.dev, run, readOutput(area, files))
	}
	a, err := f.svc.EditModel(f.ctx, f.tech, f.dev, gpoID, AreaAudit)
	if err != nil || a.(*AuditModel).Items[0].Name == "" {
		t.Fatalf("audit: %v", err)
	}
	s, err := f.svc.EditModel(f.ctx, f.tech, f.dev, gpoID, AreaScripts)
	if err != nil || *s.(*ScriptsModel).Kinds[0].Entries[0].Body != "@echo a\r\n" {
		t.Fatalf("scripts: %v", err)
	}
	one := 3
	plan, err := f.svc.PlanEdit(f.ctx, f.admin, f.dev, EditRequest{GPOID: gpoID, Area: AreaAudit, Audit: []AuditEdit{{GUID: "0CCE9215-69AE-11D9-BED3-505054503030", Value: &one}}})
	if err != nil || len(plan.Diff) != 2 {
		t.Fatalf("plan: %v %+v", err, plan)
	}
	if _, err := f.svc.EditModel(f.ctx, f.tech, f.dev, gpoID, "firewall"); err == nil {
		t.Error("an area that has no editor")
	}
	// A GPO whose files are too large is not edited.
	f.exec(`UPDATE windows_module_snapshots SET data = jsonb_set(data, '{tooLarge}', 'true') WHERE action = 'group_policy.backup_read'`)
	if _, err := f.svc.PlanEdit(f.ctx, f.admin, f.dev, EditRequest{GPOID: gpoID, Area: AreaAudit, Audit: []AuditEdit{{GUID: "0CCE9215-69AE-11D9-BED3-505054503030", Value: &one}}}); code(err) != "too_large" {
		t.Errorf("too large: %v", err)
	}
}
