package grouppolicy

import (
	"bytes"
	"encoding/base64"
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/secedit"
)

func TestRecordedLocalOutputsDecodeAndTheRealPolicyFileParses(t *testing.T) {
	c := catalog(t)
	st, _ := c.Lookup("group_policy.local_status")
	r, err := st.ParseResult(recorded(t, "local_status.txt"))
	if err != nil || !r.OK {
		t.Fatalf("status: %v", err)
	}
	var ls LocalStatus
	if err := json.Unmarshal(r.Data, &ls); err != nil || ls.Computer == "" || !ls.Secedit || !ls.MachinePolicyFile {
		t.Fatalf("status: %v %+v", err, ls)
	}
	pr, _ := c.Lookup("group_policy.local_pol_read")
	r, err = pr.ParseResult(recorded(t, "local_pol_read.txt"))
	if err != nil || !r.OK {
		t.Fatalf("pol: %v", err)
	}
	var lp LocalPolRead
	if err := json.Unmarshal(r.Data, &lp); err != nil || !lp.Computer.Present || lp.User.Present {
		t.Fatalf("pol: %v %+v", err, lp)
	}
	// A real Registry.pol, read from a Windows Server 2025 computer's own policy folder.
	entries, err := parsePolFile(lp.Computer)
	if err != nil || len(entries) == 0 {
		t.Fatalf("the real Registry.pol: %v (%d entries)", err, len(entries))
	}
	found := false
	for _, e := range entries {
		if strings.EqualFold(e.Key, `SOFTWARE\Policies\Microsoft\Edge`) {
			found = true
		}
	}
	if !found {
		t.Errorf("entries: %+v", entries)
	}
}

func TestLocalDelta(t *testing.T) {
	delta, err := BuildLocalDelta([]secedit.Op{{ID: "MinimumPasswordLength", Value: 12}, {ID: "EnableLUA", Value: 1}, {ID: "SeBackupPrivilege", Value: []any{"S-1-5-32-544"}}})
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.HasPrefix(delta, []byte{0xFF, 0xFE}) {
		t.Error("the INF is UTF-16 with a byte order mark, as secedit writes")
	}
	f, _ := secedit.ParseINF(delta)
	text := f.Text()
	for _, want := range []string{"[System Access]", "MinimumPasswordLength = 12", "[Registry Values]", "EnableLUA = 4,1", "SeBackupPrivilege = *S-1-5-32-544"} {
		if !strings.Contains(text, want) {
			t.Errorf("missing %q in\n%s", want, text)
		}
	}
	if err := CheckLocalDelta(delta); err != nil {
		t.Errorf("the typed engine's own INF was refused: %v", err)
	}
	for name, ops := range map[string][]secedit.Op{
		"empty": nil, "remove": {{ID: "MinimumPasswordLength", Remove: true}}, "bad value": {{ID: "MinimumPasswordLength", Value: 999}}, "unknown": {{ID: "Nope", Value: 1}},
	} {
		if _, err := BuildLocalDelta(ops); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	mk := func(text string) []byte { return secedit.Encode(text, secedit.UTF16LE) }
	for name, b := range map[string][]byte{
		"another section":      mk("[Unicode]\r\nUnicode=yes\r\n[Service General Setting]\r\n\"x\",4,\"D:\"\r\n"),
		"event audit":          mk("[Event Audit]\r\nAuditLogonEvents = 3\r\n"),
		"unknown key":          mk("[System Access]\r\nMinimumPasswordLength = 12\r\nForceLogoffWhenHourExpire = 1\r\n"),
		"value out of range":   mk("[System Access]\r\nMinimumPasswordLength = 9999\r\n"),
		"a right to a name":    mk("[Privilege Rights]\r\nSeBackupPrivilege = Administrators\r\n"),
		"a stray line":         mk("[System Access]\r\nMinimumPasswordLength = 12\r\nnot a setting\r\n"),
		"nothing":              mk("[Unicode]\r\nUnicode=yes\r\n[Version]\r\nRevision=1\r\n"),
		"not text":             {0xFF, 0xFE, 1},
		"the Group Membership": mk("[Group Membership]\r\n*S-1-5-32-544__Members = *S-1-5-4\r\n"),
		"a file permission":    mk("[File Security]\r\n\"C:\\x\",0,\"D:AR(A;;FA;;;WD)\"\r\n"),
	} {
		if err := CheckLocalDelta(b); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
}

func TestLocalActionsAndGates(t *testing.T) {
	c := catalog(t)
	apply, _ := c.Lookup("group_policy.local_secedit_apply")
	delta, _ := BuildLocalDelta([]secedit.Op{{ID: "MinimumPasswordLength", Value: 12}})
	var gz bytes.Buffer
	if err := gzipTo(&gz, delta); err != nil {
		t.Fatal(err)
	}
	b64 := base64.StdEncoding.EncodeToString(gz.Bytes())
	good := map[string]any{"inf": b64, "infSha256": sum(delta)}
	if err := apply.Check(good); err != nil {
		t.Fatalf("a good change: %v", err)
	}
	for name, p := range map[string]map[string]any{
		"wrong hash":  {"inf": b64, "infSha256": strings.Repeat("a", 64)},
		"not gzip":    {"inf": "AAAA", "infSha256": sum(delta)},
		"not base64":  {"inf": "!!!", "infSha256": sum(delta)},
		"other delta": {"inf": b64, "infSha256": sum([]byte("x"))},
	} {
		if err := apply.Check(p); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	// It is a change like any other (step-up, reason, manage permission) and has no approval step: a single computer is the blast radius.
	if apply.Permission != "gpo.manage" || !apply.NeedsStepUp() || !apply.Changes {
		t.Errorf("the change's rules: %+v", apply)
	}
	if NeedsApprovalCheck("group_policy.local_secedit_apply") {
		t.Error("a local change waits for a second person")
	}
	for _, name := range []string{"local_status", "local_pol_read", "local_secedit_read"} {
		a, _ := c.Lookup("group_policy." + name)
		for _, banned := range []string{"/configure", "Set-Content", "WriteAllBytes", "Remove-Item -LiteralPath $file", "Set-GPRegistryValue", "Import-GPO"} {
			if name != "local_secedit_read" && strings.Contains(a.Script, banned) {
				t.Errorf("the read %s holds %q", name, banned)
			}
		}
		if strings.Contains(a.Script, "/configure") {
			t.Errorf("the read %s configures", name)
		}
	}
	rd, _ := c.Lookup("group_policy.local_secedit_read")
	if !strings.Contains(rd.Script, "/export") {
		t.Error("the read does not export")
	}
	ap, _ := c.Lookup("group_policy.local_secedit_apply")
	for _, want := range []string{"/configure", "/areas SECURITYPOLICY", "Test-DomainJoined", "domain_joined", "infSha256"} {
		if !strings.Contains(ap.Script, want) {
			t.Errorf("local_secedit_apply lacks %q", want)
		}
	}
	// the other actions' scripts do not carry the local helpers
	if o, _ := c.Lookup("group_policy.reg_set"); strings.Contains(o.Script, "Read-LocalPol") {
		t.Error("the local helpers are in an action that is not a local one")
	}
	d := map[string]any{}
	localAuditDetails(good, d)
	if s, _ := d["set"].(string); !strings.Contains(s, "[System Access] MinimumPasswordLength = 12") {
		t.Errorf("audit details: %v", d)
	}
	localAuditDetails(map[string]any{"inf": "!!"}, d)
}
