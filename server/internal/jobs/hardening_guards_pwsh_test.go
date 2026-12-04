package jobs

import (
	"strings"
	"testing"
)

// The guards of the sign-in rights and of disabling the built-in
// Administrator (ADR-0073, amended 2026-12-04), run through PowerShell 7
// where the test finds pwsh, on contexts that stand for what the reader
// finds on a computer.

const (
	gDomain = "S-1-5-21-1-2-3"
	gLocal  = "S-1-5-21-9-9-9"
)

// guardCtx writes a context as PowerShell.
func guardCtx(agent []string, admins []string, nonLocal, agentLocal, dc, read bool) string {
	q := func(l []string) string {
		out := make([]string, len(l))
		for i, s := range l {
			out[i] = "'" + s + "'"
		}
		return "@(" + strings.Join(out, ",") + ")"
	}
	b := func(v bool) string {
		if v {
			return "$true"
		}
		return "$false"
	}
	dom := "''"
	if dc {
		dom = "'" + gDomain + "'"
	}
	return "@{ AgentSids = " + q(agent) + "; EnabledAdmins = " + q(admins) + "; NonLocalAdmin = " + b(nonLocal) +
		"; AgentLocal = " + b(agentLocal) + "; IsDC = " + b(dc) + "; DomainSid = " + dom + "; Read = " + b(read) + " }"
}

func TestGuardDenyRightRefusals(t *testing.T) {
	system := []string{"S-1-5-18"}
	two := []string{gLocal + "-500", gLocal + "-1001"}
	one := []string{gLocal + "-1001"}
	type c struct {
		name, right string
		sids        []string
		ctx         string
		refused     string // "" for allowed, else a text the refusal holds
	}
	net, inter := "SeDenyNetworkLogonRight", "SeDenyInteractiveLogonRight"
	cases := []c{
		{"guests only", net, []string{"S-1-5-32-546"}, guardCtx(system, two, false, false, false, true), ""},
		{"Administrators", inter, []string{"S-1-5-32-546", "S-1-5-32-544"}, guardCtx(system, two, false, false, false, true), "the Administrators group"},
		{"SYSTEM", "SeDenyServiceLogonRight", []string{"S-1-5-18"}, guardCtx(system, two, false, false, false, true), "SYSTEM"},
		{"the agent's own account", "SeDenyBatchLogonRight", []string{gLocal + "-1002"}, guardCtx([]string{gLocal + "-1002"}, two, false, true, false, true), "agent runs as"},
		{"the only enabled administrator", inter, one, guardCtx(system, one, false, false, false, true), "the only enabled administrator"},
		{"one of two administrators", inter, one, guardCtx(system, two, false, false, false, true), ""},
		{"Remote Management Users on the network right", net, []string{"S-1-5-32-580"}, guardCtx(system, two, false, false, false, true), "WinRM"},
		{"Remote Management Users elsewhere", inter, []string{"S-1-5-32-580"}, guardCtx(system, two, false, false, false, true), ""},
		{"local accounts, only local administrators", "SeDenyRemoteInteractiveLogonRight", []string{"S-1-5-114"}, guardCtx(system, two, false, false, false, true), "every local account"},
		{"local accounts and administrators, with a domain administrator", net, []string{"S-1-5-113"}, guardCtx(system, two, true, false, false, true), ""},
		{"local accounts, the agent runs as one", net, []string{"S-1-5-113"}, guardCtx([]string{gLocal + "-1002"}, two, true, true, false, true), "and the agent's account"},
		{"Domain Admins on a domain controller", inter, []string{gDomain + "-512"}, guardCtx(system, []string{gDomain + "-500"}, true, false, true, true), "Domain Admins"},
		{"Enterprise Admins on a domain controller", inter, []string{gDomain + "-519"}, guardCtx(system, []string{gDomain + "-500"}, true, false, true, true), "Enterprise Admins"},
		{"a domain-looking SID on a member server", inter, []string{gDomain + "-512"}, guardCtx(system, two, false, false, false, true), ""},
		{"nothing could be read", inter, []string{"S-1-5-32-546"}, guardCtx(system, two, false, false, false, false), "could not be read"},
	}
	var parts []string
	for _, k := range cases {
		parts = append(parts, "[pscustomobject]@{ Note = (Get-ErDenyRightRefusal '"+k.right+"' @('"+strings.Join(k.sids, "','")+"') "+k.ctx+") }")
	}
	got := c3Run(t, c3Scenario{}, "ConvertTo-Json -Compress @(\n"+strings.Join(parts, ",\n")+")")
	if len(got) != len(cases) {
		t.Fatalf("%d results for %d cases", len(got), len(cases))
	}
	for i, k := range cases {
		switch {
		case k.refused == "" && got[i].Note != "":
			t.Errorf("%s: refused: %s", k.name, got[i].Note)
		case k.refused != "" && !strings.Contains(got[i].Note, k.refused):
			t.Errorf("%s: %q does not say %q", k.name, got[i].Note, k.refused)
		case k.refused != "" && !strings.Contains(got[i].Note, "deny-logon-risk") && !strings.Contains(got[i].Note, "could not be read"):
			t.Errorf("%s: %q does not name the lift", k.name, got[i].Note)
		}
	}
}

func TestGuardAdminDisableRefusals(t *testing.T) {
	system := []string{"S-1-5-18"}
	cases := []struct {
		name    string
		ctx     string
		refused string
	}{
		{"only the built-in administrator", guardCtx(system, []string{gLocal + "-500"}, false, false, false, true), "local Administrators group"},
		{"no enabled administrator at all", guardCtx(system, nil, false, false, false, true), "local Administrators group"},
		{"another enabled administrator", guardCtx(system, []string{gLocal + "-500", gLocal + "-1001"}, false, false, false, true), ""},
		{"on a domain controller, no other Domain Admin", guardCtx(system, []string{gDomain + "-500"}, true, false, true, true), "Domain Admins"},
		{"on a domain controller, another Domain Admin", guardCtx(system, []string{gDomain + "-500", gDomain + "-1104"}, true, false, true, true), ""},
		{"unread", guardCtx(system, []string{gLocal + "-1001"}, false, false, false, false), "could not be read"},
	}
	var parts []string
	for _, k := range cases {
		parts = append(parts, "[pscustomobject]@{ Note = (Get-ErAdminDisableRefusal "+k.ctx+") }")
	}
	got := c3Run(t, c3Scenario{}, "ConvertTo-Json -Compress @(\n"+strings.Join(parts, ",\n")+")")
	if len(got) != len(cases) {
		t.Fatalf("%d results for %d cases", len(got), len(cases))
	}
	for i, k := range cases {
		switch {
		case k.refused == "" && got[i].Note != "":
			t.Errorf("%s: refused: %s", k.name, got[i].Note)
		case k.refused != "" && !strings.Contains(got[i].Note, k.refused):
			t.Errorf("%s: %q does not say %q", k.name, got[i].Note, k.refused)
		}
	}
}

// A deny right's setting is in place when every account it names is denied,
// whoever else is.
func TestGuardDenyRightSetting(t *testing.T) {
	sec := "[Privilege Rights]\nSeDenyNetworkLogonRight = *S-1-5-32-546,*S-1-5-113\nSeDenyInteractiveLogonRight = *S-1-5-9\n"
	def := func(key, sids string) string {
		return `(Test-ErDenyRightSetting (Def '{"id":"x","key":"` + key + `","data":` + sids + `}'))`
	}
	got := c3Run(t, c3Scenario{Secedit: sec}, "ConvertTo-Json -Compress @("+
		def("SeDenyNetworkLogonRight", `["S-1-5-32-546","S-1-5-113"]`)+","+
		def("SeDenyInteractiveLogonRight", `["S-1-5-32-546"]`)+","+
		def("SeDenyBatchLogonRight", `["S-1-5-32-546"]`)+")")
	want := []string{"in_place", "not_in_place", "not_in_place"}
	for i, w := range want {
		if got[i].State != w {
			t.Errorf("setting %d: %+v, want %s", i, got[i], w)
		}
	}
}

// The rights file apply writes holds the right and its holders on one line (a real Windows computer refused it when the
// holders were a separate line), SIDs with their asterisk and names without; a value that is neither is refused.
func TestGuardRightsFileIsOneLine(t *testing.T) {
	body := `$ErDenyRights = @('SeDenyNetworkLogonRight')
function Invoke-ErProgram {
    param([string]$Path, [string[]]$Arguments, [int]$Seconds = 60)
    $script:seen = [IO.File]::ReadAllText($Arguments[4], [Text.Encoding]::Unicode)
    return @{ ExitCode = 0 }
}
Set-ErRightsValue 'SeDenyNetworkLogonRight' 'S-1-5-32-546,Guest'
$first = $script:seen
$bad = ''
try { Set-ErRightsValue 'SeDenyNetworkLogonRight' 'S-1-5-32-546,a;b' } catch { $bad = 'refused' }
$other = ''
try { Set-ErRightsValue 'SeBackupPrivilege' 'S-1-5-32-546' } catch { $other = 'refused' }
ConvertTo-Json -Compress @([pscustomobject]@{ Note = $first }, [pscustomobject]@{ Note = $bad }, [pscustomobject]@{ Note = $other })`
	got := c3Run(t, c3Scenario{}, body)
	if len(got) != 3 {
		t.Fatalf("%+v", got)
	}
	if !strings.Contains(got[0].Note, "[Privilege Rights]\r\nSeDenyNetworkLogonRight = *S-1-5-32-546,Guest\r\n") {
		t.Errorf("the rights file: %q", got[0].Note)
	}
	if got[1].Note != "refused" || got[2].Note != "refused" {
		t.Errorf("a bad holder or a right that is not a deny right was written: %q, %q", got[1].Note, got[2].Note)
	}
}
