package grouppolicy

import (
	"encoding/json"
	"strings"
	"testing"
)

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

// ADR-0076: no request value reaches a parameter that names another computer, and this script has no request value at all.
func TestRsopScriptNamesNoComputerAndTakesNoParameter(t *testing.T) {
	c := catalog(t)
	a, _ := c.Lookup("group_policy.rsop_read")
	if len(a.Params) != 0 || a.Changes {
		t.Errorf("rsop_read takes no parameter and changes nothing: %+v", a)
	}
	b, err := scriptFS.ReadFile("scripts/rsop_read.ps1")
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	// the body is what follows the shared helpers
	body := s[strings.Index(s, "try {\n    # The resultant set"):]
	for _, banned := range []string{"-ComputerName", "-Computer ", "-CimSession", "-Server", "/s ", "$p.", "Invoke-Expression"} {
		if strings.Contains(body, banned) {
			t.Errorf("rsop_read's body holds %q", banned)
		}
	}
	if !strings.Contains(body, "gpresult.exe /scope computer /x $file /f") {
		t.Error("gpresult is called with the fixed command line")
	}
}
