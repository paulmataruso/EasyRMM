package grouppolicy

import (
	"strings"
	"testing"
)

// On a controller reached over WinRM with NTLM (a network logon), Forest.Sites is $null and a serverless LDAP bind fails, and
// IGPMDomain.GetSOM refuses a site path. The scripts name the controller and use the sites container instead (found on a real
// Windows Server 2025 domain controller, read-only).
func TestScriptsAvoidWhatFailsOnANetworkLogon(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range entries {
		b, _ := scriptFS.ReadFile("scripts/" + e.Name())
		s := string(b)
		if strings.Contains(s, "GetCurrentForest().Sites") {
			t.Errorf("%s reads Forest.Sites", e.Name())
		}
		if strings.Contains(s, ".Domain.GetSOM([string]$fn_t.dn)") {
			t.Errorf("%s asks GetSOM for a site by path", e.Name())
		}
		if strings.Count(s, ".GetSOM(") > 1 {
			t.Errorf("%s calls GetSOM outside the one site helper", e.Name())
		}
		if strings.Contains(s, "Get-SiteLinks") && !strings.Contains(s, ".GetSitesContainer(") {
			t.Errorf("%s reads site links without the sites container", e.Name())
		}
	}
}

// A key absent from a GPO answers ArgumentException 0x80070057 with the parameter keyPath, and an unknown GPO the same HRESULT
// with the parameter Guid: only the first is "empty" (seen on a real domain).
func TestMissingRegistryKeyIsEmptyButMissingGpoIsNot(t *testing.T) {
	b, _ := scriptFS.ReadFile("scripts/reg_list.ps1")
	s := string(b)
	for _, want := range []string{"-2147024809", "'keyPath'", "ParamName"} {
		if !strings.Contains(s, want) {
			t.Errorf("reg_list.ps1 lacks %s", want)
		}
	}
	if strings.Contains(s, "'Guid'") {
		t.Error("a missing GPO must not be read as an empty key")
	}
}
