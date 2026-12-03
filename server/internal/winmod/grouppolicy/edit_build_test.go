package grouppolicy

import (
	"archive/zip"
	"bytes"
	"encoding/base64"
	"encoding/json"
	"io"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/secedit"
)

const gptTmpl = "[Unicode]\r\nUnicode=yes\r\n[System Access]\r\nMinimumPasswordLength = 7\r\nPasswordComplexity = 1\r\n[Privilege Rights]\r\nSeBackupPrivilege = *S-1-5-32-544\r\n[Version]\r\nsignature=\"$CHICAGO$\"\r\nRevision=1\r\n"

func gpoFiles() map[string][]byte {
	return map[string][]byte{
		pathGptTmpl:                        secedit.Encode(gptTmpl, secedit.UTF16LE),
		pathAudit:                          []byte("Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting,Setting Value\r\n,System,Audit Logon,{0CCE9215-69AE-11D9-BED3-505054503030},Success,,1\r\n"),
		"Machine/Scripts/scripts.ini":      secedit.Encode("[Startup]\r\n0CmdLine=old.cmd\r\n0Parameters=\r\n", secedit.UTF16LE),
		"Machine/Scripts/Startup/old.cmd":  []byte("@echo old\r\n"),
		"Machine/Scripts/Startup/keep.cmd": []byte("@echo keep\r\n"),
	}
}

type unpacked struct {
	manifest struct {
		Files []manifestFile `json:"files"`
	}
	files map[string][]byte
}

func unpack(t *testing.T, out *EditOutput) unpacked {
	t.Helper()
	if sum(out.Zip) != out.SHA256 {
		t.Fatal("the hash is not the zip's")
	}
	zr, err := zip.NewReader(bytes.NewReader(out.Zip), int64(len(out.Zip)))
	if err != nil {
		t.Fatal(err)
	}
	u := unpacked{files: map[string][]byte{}}
	for _, f := range zr.File {
		rc, _ := f.Open()
		b, _ := io.ReadAll(rc)
		_ = rc.Close()
		if f.Name == "manifest.json" {
			if err := json.Unmarshal(b, &u.manifest); err != nil {
				t.Fatal(err)
			}
			continue
		}
		u.files[strings.TrimPrefix(f.Name, "files/")] = b
	}
	return u
}

func TestBuildSecurityEdit(t *testing.T) {
	files := gpoFiles()
	out, err := BuildEdit(EditRequest{Area: AreaSecurity, Security: &SecurityEdit{
		Settings: []secedit.Op{{ID: "MinimumPasswordLength", Value: 14}, {ID: "PasswordComplexity", Remove: true}, {ID: "SeBackupPrivilege", Value: []any{"S-1-5-32-544", "S-1-5-32-551"}}},
		Services: []ServiceEdit{{Name: "Spooler", Startup: 4}},
		Groups:   []GroupEdit{{Group: "S-1-5-32-555", Members: []string{"S-1-5-4"}, HasMembers: true}},
	}}, files)
	if err != nil {
		t.Fatal(err)
	}
	u := unpack(t, out)
	if len(u.manifest.Files) != 1 || u.manifest.Files[0].Path != pathGptTmpl || u.manifest.Files[0].Base != sum(files[pathGptTmpl]) || u.manifest.Files[0].Delete {
		t.Fatalf("manifest %+v", u.manifest)
	}
	f, err := secedit.ParseINF(u.files[pathGptTmpl])
	if err != nil {
		t.Fatal(err)
	}
	if v, _ := f.Get("System Access", "MinimumPasswordLength"); v != "14" {
		t.Errorf("length %q", v)
	}
	if _, ok := f.Get("System Access", "PasswordComplexity"); ok {
		t.Error("complexity not removed")
	}
	if len(f.Services()) != 1 || len(f.RestrictedGroups()) != 1 {
		t.Error("services or groups")
	}
	if v, _ := f.Get("Version", "Revision"); v != "1" || !bytes.HasPrefix(u.files[pathGptTmpl], []byte{0xFF, 0xFE}) {
		t.Error("the rest of the file or its encoding changed")
	}
	want := map[string]bool{"- MinimumPasswordLength = 7": true, "+ MinimumPasswordLength = 14": true, "- PasswordComplexity = 1": true, "+ SeBackupPrivilege = *S-1-5-32-544,*S-1-5-32-551": true}
	for _, d := range out.Diff {
		delete(want, d.Op+" "+d.Text)
	}
	if len(want) != 0 {
		t.Errorf("diff misses %v in %+v", want, out.Diff)
	}
	// A GPO with no GptTmpl.inf yet gets a new file in Windows' layout; the base hash of a file that was not there is empty.
	fresh, err := BuildEdit(EditRequest{Area: AreaSecurity, Security: &SecurityEdit{Settings: []secedit.Op{{ID: "MinimumPasswordLength", Value: 10}}}}, map[string][]byte{})
	if err != nil {
		t.Fatal(err)
	}
	fu := unpack(t, fresh)
	if fu.manifest.Files[0].Base != "" || !strings.Contains(string(fu.files[pathGptTmpl]), "\xff\xfe") && !bytes.HasPrefix(fu.files[pathGptTmpl], []byte{0xFF, 0xFE}) {
		t.Errorf("new file: %+v", fu.manifest)
	}
}

func TestBuildEditRefusals(t *testing.T) {
	files := gpoFiles()
	bad := map[string]EditRequest{
		"no area":          {Area: "x"},
		"no security":      {Area: AreaSecurity},
		"empty security":   {Area: AreaSecurity, Security: &SecurityEdit{}},
		"bad setting":      {Area: AreaSecurity, Security: &SecurityEdit{Settings: []secedit.Op{{ID: "MinimumPasswordLength", Value: 999}}}},
		"bad group":        {Area: AreaSecurity, Security: &SecurityEdit{Groups: []GroupEdit{{Group: "Admins", HasMembers: true}}}},
		"bad service":      {Area: AreaSecurity, Security: &SecurityEdit{Services: []ServiceEdit{{Name: "x", Startup: 9}}}},
		"bad permission":   {Area: AreaSecurity, Security: &SecurityEdit{Permissions: []PermEdit{{Permission: secedit.Permission{Kind: "file", Path: "a", SDDL: "no"}}}}},
		"nothing changes":  {Area: AreaSecurity, Security: &SecurityEdit{Settings: []secedit.Op{{ID: "MinimumPasswordLength", Value: 7}}}},
		"empty audit":      {Area: AreaAudit},
		"bad audit":        {Area: AreaAudit, Audit: []AuditEdit{{GUID: "nope", Value: ptr(1)}}},
		"empty scripts":    {Area: AreaScripts},
		"two of one kind":  {Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Logon"}, {Kind: "Logon"}}},
		"unknown kind":     {Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Nope"}}},
		"traversal":        {Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Startup", Entries: []ScriptItem{{Cmd: "..\\x.cmd", Body: sp("x")}}}}},
		"missing body":     {Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Startup", Entries: []ScriptItem{{Cmd: "new.cmd"}}}}},
		"huge body":        {Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Startup", Entries: []ScriptItem{{Cmd: "new.cmd", Body: sp(strings.Repeat("x", secedit.MaxScriptBody+1))}}}}},
		"null in body":     {Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Startup", Entries: []ScriptItem{{Cmd: "new.cmd", Body: sp("a\x00b")}}}}},
		"too many scripts": {Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Startup", Entries: make([]ScriptItem, secedit.MaxScripts+1)}}},
	}
	for name, req := range bad {
		if _, err := BuildEdit(req, files); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// A file the controller sent that is not text a typed editor can read is refused, not overwritten.
	if _, err := BuildEdit(EditRequest{Area: AreaSecurity, Security: &SecurityEdit{Settings: []secedit.Op{{ID: "NewGuestName", Value: "x"}}}}, map[string][]byte{pathGptTmpl: {0xFF, 0xFE, 1}}); err == nil {
		t.Error("a damaged GptTmpl.inf was overwritten")
	}
	if _, err := BuildEdit(EditRequest{Area: AreaAudit, Audit: []AuditEdit{{GUID: "0CCE9215-69AE-11D9-BED3-505054503030", Value: ptr(3)}}}, map[string][]byte{pathAudit: {0xFF, 0xFD}}); err == nil {
		t.Error("a damaged audit.csv was overwritten")
	}
	// Too large to send.
	if _, err := BuildEdit(EditRequest{Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Startup", Entries: bigScripts()}}}, map[string][]byte{}); err == nil {
		t.Error("an edit larger than the pieces can carry")
	}
}

func bigScripts() []ScriptItem {
	var out []ScriptItem
	for i := 0; i < 30; i++ {
		b := make([]byte, secedit.MaxScriptBody-10)
		for j := range b {
			b[j] = byte('a' + (j*7+i*13+(j>>3)*31)%26)
		}
		out = append(out, ScriptItem{Cmd: "big" + string(rune('a'+i)) + ".cmd", Body: sp(string(b))})
	}
	return out
}

func ptr(i int) *int      { return &i }
func sp(s string) *string { return &s }

func TestBuildAuditEdit(t *testing.T) {
	out, err := BuildEdit(EditRequest{Area: AreaAudit, Audit: []AuditEdit{{GUID: "0CCE9215-69AE-11D9-BED3-505054503030", Value: ptr(3)}, {GUID: "0CCE923F-69AE-11D9-BED3-505054503030", Value: ptr(1)}}}, gpoFiles())
	if err != nil {
		t.Fatal(err)
	}
	u := unpack(t, out)
	a, _ := secedit.ParseAudit(u.files[pathAudit])
	if v, _ := a.Value("0CCE9215-69AE-11D9-BED3-505054503030"); v != 3 {
		t.Error("logon")
	}
	if v, ok := a.Value("0CCE923F-69AE-11D9-BED3-505054503030"); !ok || v != 1 {
		t.Error("credential validation")
	}
	rm, err := BuildEdit(EditRequest{Area: AreaAudit, Audit: []AuditEdit{{GUID: "0CCE9215-69AE-11D9-BED3-505054503030"}}}, gpoFiles())
	if err != nil {
		t.Fatal(err)
	}
	if b, _ := secedit.ParseAudit(unpack(t, rm).files[pathAudit]); len(b.Rows) != 0 {
		t.Error("remove")
	}
}

func TestBuildScriptsEdit(t *testing.T) {
	files := gpoFiles()
	out, err := BuildEdit(EditRequest{Area: AreaScripts, Scripts: []ScriptsEdit{{Kind: "Startup", Entries: []ScriptItem{
		{Cmd: "keep.cmd", Params: "-a"},
		{Cmd: "new.ps1", PowerShell: true, Body: sp("Write-Output 'héllo'\r\n")},
		{Cmd: `\\srv\share\x.cmd`},
	}}}}, files)
	if err != nil {
		t.Fatalf("%v", err)
	}
	u := unpack(t, out)
	byPath := map[string]manifestFile{}
	for _, m := range u.manifest.Files {
		byPath[m.Path] = m
	}
	// scripts.ini is rewritten, psscripts.ini is new, the new script is written with a BOM (it is not ASCII), the script no longer listed is deleted.
	if m := byPath["Machine/Scripts/scripts.ini"]; m.Base != sum(files["Machine/Scripts/scripts.ini"]) {
		t.Errorf("scripts.ini: %+v", m)
	}
	if m, ok := byPath["Machine/Scripts/psscripts.ini"]; !ok || m.Base != "" {
		t.Errorf("psscripts.ini: %+v", m)
	}
	if m, ok := byPath["Machine/Scripts/Startup/old.cmd"]; !ok || !m.Delete || m.Base != sum(files["Machine/Scripts/Startup/old.cmd"]) {
		t.Errorf("old.cmd: %+v", m)
	}
	if _, ok := byPath["Machine/Scripts/Startup/keep.cmd"]; ok {
		t.Error("a script nobody changed was sent")
	}
	if b := u.files["Machine/Scripts/Startup/new.ps1"]; !bytes.HasPrefix(b, []byte{0xEF, 0xBB, 0xBF}) || !strings.Contains(string(b), "héllo") {
		t.Errorf("new.ps1: %q", b)
	}
	ini, _ := secedit.ParseINF(u.files["Machine/Scripts/scripts.ini"])
	l := ini.ScriptList("Startup")
	if len(l) != 2 || l[0].Cmd != "keep.cmd" || l[0].Params != "-a" || l[1].Cmd != `\\srv\share\x.cmd` {
		t.Errorf("list %+v", l)
	}
	ps, _ := secedit.ParseINF(u.files["Machine/Scripts/psscripts.ini"])
	if l := ps.ScriptList("Startup"); len(l) != 1 || l[0].Cmd != "new.ps1" {
		t.Errorf("ps list %+v", l)
	}
	foundBody := false
	for _, d := range out.Diff {
		if d.File == "Machine/Scripts/Startup/new.ps1" && d.Op == "+" && strings.Contains(d.Text, "héllo") {
			foundBody = true
		}
	}
	if !foundBody {
		t.Errorf("the script's text is not in the diff: %+v", out.Diff)
	}
	// Models read the same files back.
	br := &BackupRead{}
	m, err := BuildScriptsModel(br, files)
	if err != nil || len(m.Kinds) != 4 || len(m.Kinds[0].Entries) != 1 || m.Kinds[0].Entries[0].Body == nil || *m.Kinds[0].Entries[0].Body != "@echo old\r\n" {
		t.Fatalf("model: %v %+v", err, m)
	}
	sec, err := BuildSecurityModel(br, files)
	if err != nil || !sec.HasFile || len(sec.Settings) < 80 {
		t.Fatalf("security model: %v", err)
	}
	var found bool
	for _, s := range sec.Settings {
		if s.ID == "MinimumPasswordLength" && s.Present && s.Value == 7 {
			found = true
		}
	}
	if !found {
		t.Error("a present value is not in the model")
	}
	aud, err := BuildAuditModel(br, files)
	if err != nil || len(aud.Items) != 60 || aud.Items[5].Value == nil && aud.Items[5].Name == "Logon" {
		t.Fatalf("audit model: %v", err)
	}
	for _, it := range aud.Items {
		if it.Name == "Logon" && (it.Value == nil || *it.Value != 1) {
			t.Error("logon value")
		}
	}
	if _, err := BuildSecurityModel(br, map[string][]byte{pathGptTmpl: {0xFF, 0xFE, 1}}); err == nil {
		t.Error("damaged file")
	}
}

func TestEditActionsAndScripts(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"backup_read", "edit_stage", "backup_edit"} {
		if _, ok := c.Lookup("group_policy." + name); !ok {
			t.Errorf("no %s", name)
		}
	}
	read, _ := c.Lookup("group_policy.backup_read")
	if strings.Contains(read.Script, "Import-GPO") || strings.Contains(read.Script, "Set-Content") || strings.Contains(read.Script, "WriteAllBytes") {
		t.Error("the read writes or imports")
	}
	edit, _ := c.Lookup("group_policy.backup_edit")
	for _, want := range []string{"Import-GPO ", "Backup-GPO ", "Assert-Versions", "changed_meanwhile", "Test-EditPath"} {
		if !strings.Contains(edit.Script, want) {
			t.Errorf("backup_edit lacks %q", want)
		}
	}
	for _, banned := range []string{"Set-GPRegistryValue", "Copy-GPO", "Remove-GPO ", "Out-File", "Set-Content", "robocopy"} {
		if strings.Contains(edit.Script, banned) {
			t.Errorf("backup_edit holds %q", banned)
		}
	}
	// the edit is gated like any change, and a Default policy needs its name
	dp := map[string]any{"id": DefaultDomainPolicyID, "area": "security", "transferId": gpoID, "parts": 1, "zipSha256": strings.Repeat("a", 64)}
	if err := edit.Check(dp); err == nil {
		t.Error("a Default policy without its name")
	}
	if Sensitivity("group_policy.backup_edit", dp) != "default_policy" || !NeedsApprovalCheck("group_policy.backup_edit") || NeedsApprovalCheck("group_policy.edit_stage") {
		t.Error("gating")
	}
	// the result decodes strictly and keeps no zip
	r, err := edit.ParseResult(`EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"s","before":{"a":"b"},"after":{"a":"c"},"gpoId":"` + gpoID + `","gpoName":"A","backup":null,` +
		`"versionBefore":{"computer":{"directory":1,"sysvol":1},"user":{"directory":0,"sysvol":0}},"versionAfter":{"computer":{"directory":2,"sysvol":2},"user":{"directory":0,"sysvol":0}},"verified":true,"notes":[]},"error":null}`)
	if err != nil || !r.OK {
		t.Fatalf("%v", err)
	}
	if _, err := edit.ParseResult(`EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"s","before":{},"after":{},"gpoId":"","gpoName":"","backup":null,"versionBefore":null,"versionAfter":null,"verified":true,"notes":[],"extra":1},"error":null}`); err == nil {
		t.Error("an unknown field was accepted")
	}
	if base64.StdEncoding.EncodedLen(maxPayload) > EditChunks*ChunkChars {
		t.Error("the largest payload does not fit its pieces")
	}
}
