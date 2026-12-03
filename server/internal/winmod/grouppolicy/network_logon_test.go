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
	}
}
