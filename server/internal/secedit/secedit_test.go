package secedit

import (
	"bytes"
	"strings"
	"testing"
)

// A GptTmpl.inf in the layout Windows writes (the section order and wording of the Default Domain Policy), as UTF-16 with a BOM.
const sampleINF = "[Unicode]\r\nUnicode=yes\r\n" +
	"[System Access]\r\nMinimumPasswordAge = 1\r\nMaximumPasswordAge = 42\r\nMinimumPasswordLength = 7\r\nPasswordComplexity = 1\r\nPasswordHistorySize = 24\r\nLockoutBadCount = 0\r\nRequireLogonToChangePassword = 0\r\nForceLogoffWhenHourExpire = 0\r\nClearTextPassword = 0\r\nLSAAnonymousNameLookup = 0\r\n" +
	"[Kerberos Policy]\r\nMaxTicketAge = 10\r\nMaxRenewAge = 7\r\nMaxServiceAge = 600\r\nMaxClockSkew = 5\r\nTicketValidateClient = 1\r\n" +
	"[Registry Values]\r\nMACHINE\\System\\CurrentControlSet\\Control\\Lsa\\LmCompatibilityLevel=4,5\r\nMACHINE\\Software\\Microsoft\\Windows\\CurrentVersion\\Policies\\System\\LegalNoticeCaption=1,Authorized use only\r\n" +
	"[Privilege Rights]\r\nSeNetworkLogonRight = *S-1-1-0,*S-1-5-32-544,*S-1-5-11\r\nSeBackupPrivilege = *S-1-5-32-544,*S-1-5-32-551\r\n" +
	"[Group Membership]\r\n*S-1-5-32-544__Members = *S-1-5-21-1-2-3-500\r\n*S-1-5-32-544__Memberof =\r\n" +
	"[Service General Setting]\r\n\"Spooler\",4,\"D:AR(A;;CCLCSWRPWPDTLOCRRC;;;SY)\"\r\n" +
	"[Registry Keys]\r\n\"MACHINE\\SOFTWARE\\Contoso\",0,\"D:AR(A;CI;KA;;;BA)\"\r\n" +
	"[File Security]\r\n\"%SystemRoot%\\Temp\",0,\"D:AR(A;OICI;FA;;;BA)\"\r\n" +
	"[Version]\r\nsignature=\"$CHICAGO$\"\r\nRevision=1\r\n"

func sample() []byte { return Encode(sampleINF, UTF16LE) }

func TestINFRoundTripIsByteForByte(t *testing.T) {
	for name, b := range map[string][]byte{
		"utf16": sample(), "utf8 bom": Encode(sampleINF, UTF8BOM), "utf8": Encode(sampleINF, UTF8),
		"comments and blanks": Encode("; a comment\r\n[A]\r\n; note\r\nk = v\r\n\r\n\"quoted\",1,\"x\"\r\n[B]\r\nz=1\r\n", UTF16LE),
	} {
		f, err := ParseINF(b)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		if !bytes.Equal(f.Bytes(), b) {
			t.Errorf("%s: the file does not round trip", name)
		}
	}
	if f, err := ParseINF(nil); err != nil || len(f.Sections) != 0 {
		t.Errorf("an empty file: %v", err)
	}
	for name, b := range map[string][]byte{"odd utf16": {0xFF, 0xFE, 1}, "bad utf8": {0xFF, 0xFD, 'a'}, "too big": make([]byte, MaxFile+1)} {
		if _, err := ParseINF(b); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
}

func TestINFEditKeepsEverythingElse(t *testing.T) {
	f, _ := ParseINF(sample())
	if v, _ := f.Get("system access", "minimumpasswordlength"); v != "7" {
		t.Fatalf("get: %q", v)
	}
	f.Set("System Access", "MinimumPasswordLength", "14")
	f.Set("Event Audit", "AuditLogonEvents", "3")
	if !f.Delete("Kerberos Policy", "MaxClockSkew") || f.Delete("Kerberos Policy", "Nothing") || f.Delete("No Section", "x") {
		t.Fatal("delete")
	}
	out := f.Text()
	if !strings.Contains(out, "MinimumPasswordLength = 14\r\n") || !strings.Contains(out, "[Event Audit]\r\nAuditLogonEvents = 3\r\n") || strings.Contains(out, "MaxClockSkew") {
		t.Fatalf("edit:\n%s", out)
	}
	for _, kept := range []string{`"Spooler",4,`, "SeBackupPrivilege = *S-1-5-32-544,*S-1-5-32-551", "signature=\"$CHICAGO$\"", "MaximumPasswordAge = 42"} {
		if !strings.Contains(out, kept) {
			t.Errorf("lost %q", kept)
		}
	}
	// An emptied section goes.
	g := NewINF()
	g.Set("Kerberos Policy", "MaxClockSkew", "5")
	g.Delete("Kerberos Policy", "MaxClockSkew")
	if strings.Contains(g.Text(), "Kerberos") || !strings.Contains(g.Text(), "Unicode=yes") || !bytes.HasPrefix(g.Bytes(), []byte{0xFF, 0xFE}) {
		t.Errorf("new file:\n%s", g.Text())
	}
}

func TestTypedSettings(t *testing.T) {
	f, _ := ParseINF(sample())
	get := func(id string) any {
		s, ok := Lookup(id)
		if !ok {
			t.Fatalf("no setting %s", id)
		}
		v, _ := f.Value(s)
		return v
	}
	if get("MinimumPasswordLength") != 7 || get("PasswordComplexity") != 1 || get("LmCompatibilityLevel") != 5 || get("LegalNoticeCaption") != "Authorized use only" {
		t.Fatal("read")
	}
	if p := get("SeNetworkLogonRight").([]string); len(p) != 3 || p[1] != "*S-1-5-32-544" {
		t.Fatalf("rights: %v", p)
	}
	if v := get("EnableLUA"); v != nil {
		t.Fatalf("an absent setting reads as %v", v)
	}
	err := Apply(f, []Op{
		{ID: "MinimumPasswordLength", Value: float64(14)},
		{ID: "PasswordComplexity", Value: "0"},
		{ID: "LmCompatibilityLevel", Value: float64(3)},
		{ID: "EnableLUA", Value: float64(1)},
		{ID: "LegalNoticeText", Value: "Keep out"},
		{ID: "NewAdministratorName", Value: "Root"},
		{ID: "SeNetworkLogonRight", Value: []any{"S-1-5-32-544", "*S-1-5-11", "S-1-5-32-544"}},
		{ID: "SeBackupPrivilege", Value: []any{}},
		{ID: "MaxServiceAge", Remove: true},
	})
	if err != nil {
		t.Fatal(err)
	}
	out := f.Text()
	for _, want := range []string{
		"MinimumPasswordLength = 14\r\n", "PasswordComplexity = 0\r\n", `MACHINE\System\CurrentControlSet\Control\Lsa\LmCompatibilityLevel = 4,3`,
		`MACHINE\Software\Microsoft\Windows\CurrentVersion\Policies\System\EnableLUA = 4,1`, `LegalNoticeText = 1,Keep out`, `NewAdministratorName = "Root"`,
		"SeNetworkLogonRight = *S-1-5-32-544,*S-1-5-11\r\n", "SeBackupPrivilege = \r\n",
	} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in\n%s", want, out)
		}
	}
	if strings.Contains(out, "MaxServiceAge") {
		t.Error("a removed setting is still there")
	}
	if v, _ := f.Value(mustLookup(t, "SeBackupPrivilege")); len(v.([]string)) != 0 {
		t.Error("no one is an empty list, not Not Configured")
	}
}

func mustLookup(t *testing.T, id string) Setting {
	t.Helper()
	s, ok := Lookup(id)
	if !ok {
		t.Fatalf("no setting %s", id)
	}
	return s
}

func TestApplyRefusesBadValuesAndChangesNothing(t *testing.T) {
	f, _ := ParseINF(sample())
	before := f.Text()
	for name, op := range map[string]Op{
		"unknown id":     {ID: "Nope", Value: 1},
		"too low":        {ID: "MinimumPasswordAge", Value: -1},
		"too high":       {ID: "PasswordHistorySize", Value: 25},
		"not a number":   {ID: "MinimumPasswordLength", Value: "abc"},
		"fraction":       {ID: "MinimumPasswordLength", Value: 1.5},
		"enum choice":    {ID: "ConsentPromptBehaviorUser", Value: float64(2)},
		"bool range":     {ID: "PasswordComplexity", Value: float64(2)},
		"text type":      {ID: "NewGuestName", Value: 3},
		"text quote":     {ID: "NewGuestName", Value: `a"b`},
		"text newline":   {ID: "LegalNoticeText", Value: "a\r\nb"},
		"text too long":  {ID: "NewGuestName", Value: strings.Repeat("a", 21)},
		"not a sid":      {ID: "SeNetworkLogonRight", Value: []any{"Administrators"}},
		"principal type": {ID: "SeNetworkLogonRight", Value: []any{1}},
		"not a list":     {ID: "SeNetworkLogonRight", Value: "S-1-1-0"},
		"too many":       {ID: "SeNetworkLogonRight", Value: strings.Split(strings.Repeat("S-1-5-32-544,", 61), ",")},
	} {
		if err := Apply(f, []Op{{ID: "MinimumPasswordLength", Value: 9}, op}); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if f.Text() != before {
		t.Error("a refused change altered the file")
	}
}

func TestCatalogueIsConsistent(t *testing.T) {
	seen := map[string]bool{}
	for _, s := range Catalogue() {
		if seen[s.ID] {
			t.Errorf("%s twice", s.ID)
		}
		seen[s.ID] = true
		if s.Label == "" || s.Section == "" || s.Key == "" || s.Group == "" {
			t.Errorf("%s is incomplete", s.ID)
		}
		if s.Kind == "enum" {
			for _, o := range s.Options {
				if o.Value < s.Min || o.Value > s.Max {
					t.Errorf("%s: option %d outside %d..%d", s.ID, o.Value, s.Min, s.Max)
				}
			}
			if len(s.Options) == 0 {
				t.Errorf("%s: no options", s.ID)
			}
		}
	}
	if len(seen) < 80 {
		t.Errorf("only %d settings", len(seen))
	}
}

func TestRestrictedGroupsServicesAndPermissions(t *testing.T) {
	f, _ := ParseINF(sample())
	gs := f.RestrictedGroups()
	if len(gs) != 1 || gs[0].Group != "*S-1-5-32-544" || len(gs[0].Members) != 1 || !gs[0].HasMem || !gs[0].HasOf || len(gs[0].MemberOf) != 0 {
		t.Fatalf("%+v", gs)
	}
	if err := f.SetRestrictedGroup("S-1-5-32-555", []string{"S-1-5-4"}, nil, true, false); err != nil {
		t.Fatal(err)
	}
	if err := f.SetRestrictedGroup("S-1-5-32-544", nil, nil, false, false); err == nil {
		t.Error("a group with nothing to restrict")
	}
	if err := f.SetRestrictedGroup("Administrators", []string{"S-1-5-4"}, nil, true, false); err == nil {
		t.Error("a name instead of a SID")
	}
	if len(f.RestrictedGroups()) != 2 {
		t.Fatalf("%+v", f.RestrictedGroups())
	}
	f.RemoveRestrictedGroup("S-1-5-32-544")
	if gs := f.RestrictedGroups(); len(gs) != 1 || gs[0].Group != "*S-1-5-32-555" {
		t.Fatalf("%+v", gs)
	}

	if svc := f.Services(); len(svc) != 1 || svc[0].Name != "Spooler" || svc[0].Startup != 4 {
		t.Fatalf("%+v", svc)
	}
	if err := f.SetService("Spooler", 2); err != nil {
		t.Fatal(err)
	}
	if err := f.SetService("W32Time", 3); err != nil {
		t.Fatal(err)
	}
	svc := f.Services()
	if len(svc) != 2 || svc[0].Startup != 2 || !strings.HasPrefix(svc[0].SDDL, "D:AR(A;;CCLCSWRPWPDTLOCRRC;;;SY)") || svc[1].SDDL != DefaultServiceSDDL {
		t.Fatalf("%+v", svc)
	}
	for _, bad := range []struct {
		n string
		s int
	}{{"", 2}, {`a"b`, 2}, {"x", 1}, {"x", 5}} {
		if f.SetService(bad.n, bad.s) == nil {
			t.Errorf("%v accepted", bad)
		}
	}
	f.RemoveService("spooler")
	if len(f.Services()) != 1 {
		t.Error("remove")
	}

	if ps := f.Permissions(); len(ps) != 2 || ps[0].Kind != "registry" || ps[0].Path != `MACHINE\SOFTWARE\Contoso` || ps[1].Kind != "file" {
		t.Fatalf("%+v", ps)
	}
	if err := f.SetPermission(Permission{Kind: "registry", Path: `MACHINE\SOFTWARE\Contoso`, Mode: 1, SDDL: "D:AR(A;CI;KR;;;BU)"}); err != nil {
		t.Fatal(err)
	}
	if err := f.SetPermission(Permission{Kind: "file", Path: `C:\Data`, Mode: 2, SDDL: "D:PAR(A;OICI;FA;;;SY)"}); err != nil {
		t.Fatal(err)
	}
	if ps := f.Permissions(); len(ps) != 3 || ps[0].Mode != 1 {
		t.Fatalf("%+v", ps)
	}
	for name, p := range map[string]Permission{
		"kind": {Kind: "x", Path: "a", SDDL: "D:AR"}, "empty path": {Kind: "file", SDDL: "D:AR"}, "quote": {Kind: "file", Path: `a"b`, SDDL: "D:AR"},
		"registry root": {Kind: "registry", Path: `HKLM\X`, SDDL: "D:AR"}, "mode": {Kind: "file", Path: "a", Mode: 3, SDDL: "D:AR"},
		"sddl": {Kind: "file", Path: "a", SDDL: "not sddl"}, "no sddl": {Kind: "file", Path: "a"},
	} {
		if f.SetPermission(p) == nil {
			t.Errorf("%s accepted", name)
		}
	}
	f.RemovePermission("file", `c:\data`)
	f.RemovePermission("registry", `MACHINE\SOFTWARE\Contoso`)
	if len(f.Permissions()) != 1 {
		t.Errorf("%+v", f.Permissions())
	}
}

const sampleAudit = "Machine Name,Policy Target,Subcategory,Subcategory GUID,Inclusion Setting,Exclusion Setting,Setting Value\r\n" +
	",System,Audit Credential Validation,{0CCE923F-69AE-11D9-BED3-505054503030},Success and Failure,,3\r\n" +
	",System,Audit Logon,{0CCE9215-69AE-11D9-BED3-505054503030},Success,,1\r\n" +
	"odd line that is not understood\r\n"

func TestAuditCSV(t *testing.T) {
	a, err := ParseAudit([]byte(sampleAudit))
	if err != nil {
		t.Fatal(err)
	}
	if string(a.Bytes()) != sampleAudit {
		t.Errorf("round trip:\n%s", a.Bytes())
	}
	if v, ok := a.Value("0cce923f-69ae-11d9-bed3-505054503030"); !ok || v != 3 {
		t.Fatalf("value %d %v", v, ok)
	}
	if err := a.Set("0CCE9215-69AE-11D9-BED3-505054503030", 3); err != nil {
		t.Fatal(err)
	}
	if err := a.Set("0CCE9217-69AE-11D9-BED3-505054503030", 2); err != nil {
		t.Fatal(err)
	}
	a.Remove("0CCE923F-69AE-11D9-BED3-505054503030")
	out := string(a.Bytes())
	for _, want := range []string{",System,Audit Logon,{0CCE9215-69AE-11D9-BED3-505054503030},Success and Failure,,3\r\n", ",System,Audit Account Lockout,{0CCE9217-69AE-11D9-BED3-505054503030},Failure,,2\r\n", "odd line that is not understood\r\n"} {
		if !strings.Contains(out, want) {
			t.Errorf("missing %q in\n%s", want, out)
		}
	}
	if strings.Contains(out, "Credential Validation") {
		t.Error("remove")
	}
	for name, err := range map[string]error{
		"not a guid": a.Set("nope", 1), "unknown guid": a.Set("11111111-69AE-11D9-BED3-505054503030", 1), "value": a.Set("0CCE9215-69AE-11D9-BED3-505054503030", 4),
	} {
		if err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	if len(AuditSubcategories) != 60 || len(NewAudit().Bytes()) == 0 || AuditLabel(0) != "No Auditing" || AuditLabel(2) != "Failure" {
		t.Error("catalogue")
	}
	if _, err := ParseAudit([]byte{0xFF, 0xFD}); err == nil {
		t.Error("bad file")
	}
	for _, s := range AuditSubcategories {
		if !guidRe.MatchString(s.GUID) {
			t.Errorf("%s: bad GUID", s.Name)
		}
	}
}

func TestScriptLists(t *testing.T) {
	f, _ := ParseINF(Encode("[ScriptsConfig]\r\nStartExecutePSFirst=true\r\n[Startup]\r\n0CmdLine=a.cmd\r\n0Parameters=-x\r\n1CmdLine=\\\\srv\\share\\b.cmd\r\n1Parameters=\r\n", UTF16LE))
	l := f.ScriptList("Startup")
	if len(l) != 2 || l[0].Cmd != "a.cmd" || l[0].Params != "-x" || l[1].Cmd != `\\srv\share\b.cmd` {
		t.Fatalf("%+v", l)
	}
	if err := f.SetScriptList("Startup", []ScriptEntry{{Cmd: "c.ps1", Params: "-Mode 1"}, {Cmd: "a.cmd"}}); err != nil {
		t.Fatal(err)
	}
	out := f.Text()
	if !strings.Contains(out, "0CmdLine = c.ps1\r\n0Parameters = -Mode 1\r\n1CmdLine = a.cmd\r\n1Parameters = \r\n") || !strings.Contains(out, "StartExecutePSFirst=true") {
		t.Fatalf("%s", out)
	}
	if err := f.SetScriptList("Startup", nil); err != nil || strings.Contains(f.Text(), "[Startup]") {
		t.Fatalf("emptied list: %v\n%s", err, f.Text())
	}
	for name, e := range map[string]ScriptEntry{"traversal": {Cmd: `..\x.cmd`}, "empty": {Cmd: ""}, "chars": {Cmd: "a;b.cmd"}, "newline": {Cmd: "a.cmd", Params: "x\ny"}, "long params": {Cmd: "a.cmd", Params: strings.Repeat("x", 501)}} {
		if f.SetScriptList("Logon", []ScriptEntry{e}) == nil {
			t.Errorf("%s accepted", name)
		}
	}
	if f.SetScriptList("Nope", nil) == nil || f.SetScriptList("Logon", make([]ScriptEntry, MaxScripts+1)) == nil {
		t.Error("kind and count")
	}
	if SideOf("Logon") != "User" || SideOf("Startup") != "Machine" || SideOf("x") != "" || !InGPO("a.cmd") || InGPO(`\\s\x.cmd`) {
		t.Error("sides")
	}
}
