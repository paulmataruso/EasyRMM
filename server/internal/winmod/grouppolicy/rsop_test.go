package grouppolicy

import (
	"encoding/json"
	"encoding/xml"
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// A GPO that gpresult filters out in the user scope carries its GUID as its name and its domain in Path/Domain (read from a real
// Windows 11 domain member). The script reads the display name from the policy object by that GUID and domain, and keeps the GUID
// when the read fails.
func TestRsopResolvesFilteredGpoNames(t *testing.T) {
	b, err := os.ReadFile(filepath.Join("testdata", "sample", "rsop_filtered_user.xml"))
	if err != nil {
		t.Fatal(err)
	}
	var doc struct {
		GPO struct {
			Name string `xml:"Name"`
			Path struct {
				Domain string `xml:"Domain"`
			} `xml:"Path"`
		} `xml:"UserResults>GPO"`
	}
	if err := xml.Unmarshal(b, &doc); err != nil {
		t.Fatal(err)
	}
	if !regexp.MustCompile(`^\{[0-9A-Fa-f-]{36}\}$`).MatchString(doc.GPO.Name) || doc.GPO.Path.Domain != "easyrmm-test.lab" {
		t.Fatalf("sample: %+v", doc)
	}
	s, err := scriptFS.ReadFile("scripts/rsop_read.ps1")
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{`'^\{[0-9A-Fa-f-]{36}\}$'`, "CN=Policies,CN=System,", "displayName", "$gpoName", "$g.Path.Domain"} {
		if !strings.Contains(string(s), want) {
			t.Errorf("rsop_read does not resolve a GUID name: missing %q", want)
		}
	}
}

// The sample is the output of rsop_read, run as it is in Windows PowerShell 5.1 under strict mode on a Windows Server 2025 domain
// controller (it reads the computer's own result with gpresult and keeps a summary; nothing is changed).
func TestRsopSampleDecodes(t *testing.T) {
	c := catalog(t)
	a, ok := c.Lookup("group_policy.rsop_read")
	if !ok {
		t.Fatal("no rsop_read action")
	}
	r, err := a.ParseResult(recorded(t, "rsop_read.txt"))
	if err != nil || !r.OK {
		t.Fatalf("%v", err)
	}
	var v Rsop
	if err := json.Unmarshal(r.Data, &v); err != nil {
		t.Fatal(err)
	}
	if v.Computer == "" || v.Domain != "dhitechnical.com" || len(v.GPOs) < 3 || len(v.Searched) < 3 || len(v.Extensions) < 2 || v.RegistrySettings == 0 || v.SecurityGroups == 0 {
		t.Fatalf("%+v", v)
	}
	var applied, notValid int
	for _, g := range v.GPOs {
		if g.ID == "" || g.Link == "" {
			t.Errorf("a GPO without an identifier or a link: %+v", g)
		}
		if g.Valid && g.FilterAllowed && !g.AccessDenied {
			applied++
		} else {
			notValid++
		}
	}
	if applied == 0 || notValid == 0 {
		t.Errorf("the sample holds both applied and unapplied GPOs: %d %d", applied, notValid)
	}
}

// ADR-0076: no request value reaches a parameter that names another computer. The one parameter is a user (DOMAIN\name), checked by the
// server and again by the script, and it is one argument to gpresult, never part of a command line or a computer name.
func TestRsopScriptNamesNoComputerAndTakesOnlyAUser(t *testing.T) {
	c := catalog(t)
	a, _ := c.Lookup("group_policy.rsop_read")
	if len(a.Params) != 1 || a.Params[0].Name != "user" || a.Params[0].Required || a.Params[0].Pattern == nil || a.Changes {
		t.Errorf("rsop_read takes one optional parameter, user, and changes nothing: %+v", a)
	}
	b, err := scriptFS.ReadFile("scripts/rsop_read.ps1")
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	// the body is what follows the shared helpers
	body := s[strings.Index(s, "try {\n    # The resultant set"):]
	for _, banned := range []string{"-ComputerName", "-Computer ", "-CimSession", "-Server", "/s ", "Invoke-Expression"} {
		if strings.Contains(body, banned) {
			t.Errorf("rsop_read's body holds %q", banned)
		}
	}
	if strings.Count(body, "$p.") != 1 || !strings.Contains(body, "$user = [string]$p.user") {
		t.Error("the user is the only request value the body reads")
	}
	if !strings.Contains(body, "gpresult.exe /scope computer /x $file /f") || !strings.Contains(body, "gpresult.exe /scope user /user $user /x $file /f") {
		t.Error("gpresult is called with the two fixed command lines")
	}
	if strings.Contains(s, "$fn_LASTEXITCODE") || !strings.Contains(s, "function Test-DomainJoined") {
		t.Error("rsop_read uses Test-DomainJoined, so it carries it")
	}
}

func TestRsopUserIsOneDomainAccountName(t *testing.T) {
	for _, ok := range []string{`CORP\jsmith`, `corp.example\j.smith-2`, `EXAMPLE\Jo Smith`, `CORP\svc$`} {
		if !rsopUser.MatchString(ok) {
			t.Errorf("%q is a user", ok)
		}
	}
	for _, bad := range []string{``, `jsmith`, `CORP\`, `\jsmith`, `CORP\/x`, `CORP\a b"`, `/s\x`, `-x\y`, `CORP\a;b`, "CORP\\a\n", `CORP\a\b`, `CORP\$(x)`, `CORP\a|b`, `CORP\a&b`, `CORP\a'b`} {
		if rsopUser.MatchString(bad) {
			t.Errorf("%q must be refused", bad)
		}
	}
}
