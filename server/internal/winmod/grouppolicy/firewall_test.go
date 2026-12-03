package grouppolicy

import (
	"strings"
	"testing"
)

func TestFirewallParameters(t *testing.T) {
	why := `"reason":"Open the port for the office"`
	c := catalog(t)
	set, _ := c.Lookup("group_policy.fw_rule_set")
	good := map[string]any{
		"id": gpoID, "displayName": "Allow RDP from the office", "direction": "Inbound", "action": "Allow", "enabled": true, "profile": "Domain,Private",
		"protocol": "TCP", "localPort": "3389,5985-5986", "remoteAddress": "10.0.0.0/8,LocalSubnet,192.168.1.10-192.168.1.20", "program": `%SystemRoot%\System32\svchost.exe`,
	}
	if err := set.Check(good); err != nil {
		t.Fatalf("a good rule: %v", err)
	}
	with := func(k string, v any) map[string]any {
		m := map[string]any{}
		for a, b := range good {
			m[a] = b
		}
		if v == nil {
			delete(m, k)
		} else {
			m[k] = v
		}
		return m
	}
	for name, p := range map[string]map[string]any{
		"ports without a protocol": with("protocol", "ICMPv4"),
		"new rule without a name":  with("displayName", nil),
		"new rule without action":  with("action", nil),
		"default policy no name":   with("id", DefaultDomainPolicyID),
	} {
		if err := set.Check(p); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// An existing rule needs no name, direction or action to change one thing.
	if err := set.Check(map[string]any{"id": gpoID, "ruleName": "{1A2B3C4D-0000-4000-8000-000000000001}", "enabled": false}); err != nil {
		t.Errorf("a change of an existing rule: %v", err)
	}

	for name, bad := range map[string]string{
		"port":      `{"id":"` + gpoID + `","displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"80;81",` + why + `}`,
		"port 2":    `{"id":"` + gpoID + `","displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"99999999",` + why + `}`,
		"address":   `{"id":"` + gpoID + `","displayName":"x","direction":"Inbound","action":"Allow","remoteAddress":"1.1.1.1; calc",` + why + `}`,
		"program":   `{"id":"` + gpoID + `","displayName":"x","direction":"Inbound","action":"Allow","program":"\\\\srv\\x.exe\"",` + why + `}`,
		"profile":   `{"id":"` + gpoID + `","displayName":"x","direction":"Inbound","action":"Allow","profile":"Domain,Everyone",` + why + `}`,
		"protocol":  `{"id":"` + gpoID + `","displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP; x",` + why + `}`,
		"direction": `{"id":"` + gpoID + `","displayName":"x","direction":"Sideways","action":"Allow",` + why + `}`,
		"rule name": `{"id":"` + gpoID + `","ruleName":"a'b","enabled":true,` + why + `}`,
	} {
		if err := validate(t, "fw_rule_set", bad); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	for _, ok := range []string{
		`{"id":"` + gpoID + `","displayName":"x","direction":"Inbound","action":"Block","protocol":"UDP","localPort":"Any","remotePort":"53",` + why + `}`,
		`{"id":"` + gpoID + `","displayName":"x","direction":"Outbound","action":"Allow","localAddress":"fe80::1/64,DNS","program":"Any",` + why + `}`,
	} {
		if err := validate(t, "fw_rule_set", ok); err != nil {
			t.Errorf("a good set of parameters: %v", err)
		}
	}
	prof, _ := c.Lookup("group_policy.fw_profile_set")
	if err := prof.Check(map[string]any{"id": gpoID, "profileName": "Public"}); err == nil {
		t.Error("a profile change that changes nothing")
	}
	if err := prof.Check(map[string]any{"id": gpoID, "profileName": "Public", "inbound": "Block"}); err != nil {
		t.Errorf("a profile change: %v", err)
	}
	if err := validate(t, "fw_profile_set", `{"id":"`+gpoID+`","profileName":"Home","inbound":"Block",`+why+`}`); err == nil {
		t.Error("an unknown profile")
	}
	if err := validate(t, "fw_profile_set", `{"id":"`+gpoID+`","profileName":"Public","logFile":"..\\x.log",`+why+`}`); err == nil {
		t.Error("a relative log file")
	}
	if !NeedsApprovalCheck("group_policy.fw_rule_set") || !NeedsApprovalCheck("group_policy.fw_rule_remove") || !NeedsApprovalCheck("group_policy.fw_profile_set") || NeedsApprovalCheck("group_policy.fw_list") {
		t.Error("gating")
	}
	if Sensitivity("group_policy.fw_rule_remove", map[string]any{"id": DefaultControllersPolicyID}) != "default_policy" {
		t.Error("a Default policy's firewall")
	}
}

func TestFirewallScriptsUseTheDocumentedSession(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"fw_rule_set", "fw_rule_remove", "fw_profile_set"} {
		a, _ := c.Lookup("group_policy." + name)
		for _, want := range []string{"Open-NetGPO ", "Save-NetGPO ", "-GPOSession", "Assert-Versions", "Save-GpoBackup"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s lacks %q", name, want)
			}
		}
		for _, banned := range []string{"Import-GPO", "netsh", "reg.exe", "Registry.pol", "Set-Content", "New-NetFirewallRule -PolicyStore", "Out-File"} {
			if strings.Contains(a.Script, banned) {
				t.Errorf("%s holds %q", name, banned)
			}
		}
	}
	list, _ := c.Lookup("group_policy.fw_list")
	if strings.Contains(list.Script, "Save-NetGPO") || strings.Contains(list.Script, "Open-NetGPO") || !strings.Contains(list.Script, "-PolicyStore") {
		t.Error("the read opens a session or does not read by policy store")
	}
	r, err := list.ParseResult(`EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"gpoId":"` + gpoID + `","truncated":false,"rules":[{"name":"{1}","displayName":"Allow RDP","description":"","group":"","enabled":true,"direction":"Inbound","action":"Allow","profile":"Domain","protocol":"TCP","localPort":"3389","remotePort":"","localAddress":"","remoteAddress":"","program":""}],` +
		`"profiles":[{"name":"Domain","enabled":"True","defaultInbound":"Block","defaultOutbound":"Allow","logAllowed":"False","logBlocked":"True","logFile":"","logSizeKb":4096}]},"error":null}`)
	if err != nil || !r.OK {
		t.Fatal(err)
	}
}
