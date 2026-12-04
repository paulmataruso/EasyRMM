package grouppolicy

import (
	"strings"
	"testing"
)

func TestNetworkPolicyChangesRunThroughTheGates(t *testing.T) {
	c := catalog(t)
	for _, a := range netPolicyActions() {
		short := strings.TrimPrefix(a.Name, "group_policy.")
		if _, ok := c.Lookup(a.Name); !ok {
			t.Errorf("%s is not in the catalogue", a.Name)
		}
		if !a.Changes {
			continue
		}
		if !modifies[short] || !contentChange[short] {
			t.Errorf("%s changes a GPO but is not in the lists the gates read (a Default policy and a sensitive link would pass without an approval)", short)
		}
		if !a.NeedsStepUp() {
			t.Errorf("%s needs no step-up", short)
		}
	}
	for _, name := range []string{"qos_set", "qos_remove", "nrpt_set", "nrpt_remove", "ipsec_set", "ipsec_remove", "perm_set", "perm_remove"} {
		a, ok := c.Lookup("group_policy." + name)
		if !ok || !a.Changes || a.Script == "" {
			t.Errorf("%s: %+v", name, a)
		}
	}
	if a, _ := c.Lookup("group_policy.perm_remove"); !a.Destructive {
		t.Error("removing a permission is not confirmed by the GPO's name")
	}
}

func TestQosParameters(t *testing.T) {
	why := `"reason":"Prioritise voice traffic"`
	c := catalog(t)
	set, _ := c.Lookup("group_policy.qos_set")
	good := map[string]any{"id": gpoID, "policyName": "Voice", "create": true, "ipProtocol": "UDP", "dstPortStart": int64(16384), "dstPortEnd": int64(32767), "dscp": int64(46)}
	if err := set.Check(good); err != nil {
		t.Fatalf("a good policy: %v", err)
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
		"a policy that does nothing":    with("dscp", nil),
		"ports without a protocol":      with("ipProtocol", nil),
		"ports the wrong way round":     with("dstPortStart", int64(40000)),
		"a change that changes nothing": {"id": gpoID, "policyName": "Voice"},
		"default policy no name":        with("id", DefaultDomainPolicyID),
	} {
		if err := set.Check(p); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	for name, bad := range map[string]string{
		"dscp":     `{"id":"` + gpoID + `","policyName":"V","create":true,"dscp":64,` + why + `}`,
		"priority": `{"id":"` + gpoID + `","policyName":"V","create":true,"priority8021":8,` + why + `}`,
		"name":     `{"id":"` + gpoID + `","policyName":"V'; calc","create":true,"dscp":1,` + why + `}`,
		"app":      `{"id":"` + gpoID + `","policyName":"V","create":true,"dscp":1,"appPath":"a|b",` + why + `}`,
		"prefix":   `{"id":"` + gpoID + `","policyName":"V","create":true,"dscp":1,"srcPrefix":"1.1.1.1; x",` + why + `}`,
		"protocol": `{"id":"` + gpoID + `","policyName":"V","create":true,"dscp":1,"ipProtocol":"ICMP",` + why + `}`,
		"user":     `{"id":"` + gpoID + `","policyName":"V","create":true,"dscp":1,"user":"a\"b",` + why + `}`,
		"profile":  `{"id":"` + gpoID + `","policyName":"V","create":true,"dscp":1,"networkProfile":"Home",` + why + `}`,
	} {
		if err := validate(t, "qos_set", bad); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if err := validate(t, "qos_set", `{"id":"`+gpoID+`","policyName":"Voice (UDP)","create":true,"ipProtocol":"UDP","appPath":"*.exe","user":"CORP\\Staff","dscp":46,"throttleRate":-1,`+why+`}`); err != nil {
		t.Errorf("a good set of parameters: %v", err)
	}
}

func TestNrptParameters(t *testing.T) {
	why := `"reason":"Send the corporate names to the internal DNS"`
	c := catalog(t)
	set, _ := c.Lookup("group_policy.nrpt_set")
	if err := set.Check(map[string]any{"id": gpoID, "namespace": ".corp.example", "nameServers": "10.0.0.2,10.0.0.3"}); err != nil {
		t.Errorf("a new rule: %v", err)
	}
	for name, p := range map[string]map[string]any{
		"a new rule without a namespace": {"id": gpoID, "nameServers": "10.0.0.2"},
		"a change that changes nothing":  {"id": gpoID, "ruleName": "{1A2B3C4D-0000-4000-8000-000000000001}"},
	} {
		if err := set.Check(p); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	for name, bad := range map[string]string{
		"namespace":   `{"id":"` + gpoID + `","namespace":"a.com; calc",` + why + `}`,
		"nameserver":  `{"id":"` + gpoID + `","namespace":".a.com","nameServers":"dns.example",` + why + `}`,
		"rule name":   `{"id":"` + gpoID + `","ruleName":"x","comment":"c",` + why + `}`,
		"remove name": `{"id":"` + gpoID + `","ruleName":"{1}",` + why + `}`,
	} {
		action := "nrpt_set"
		if name == "remove name" {
			action = "nrpt_remove"
		}
		if err := validate(t, action, bad); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	for _, ok := range []string{
		`{"id":"` + gpoID + `","namespace":".corp.example,10.1.0.0/16,.","nameServers":"10.0.0.2,fd00::53","dnssec":true,"comment":"corp",` + why + `}`,
		`{"id":"` + gpoID + `","ruleName":"{1A2B3C4D-0000-4000-8000-000000000001}","comment":"",` + why + `}`,
	} {
		if err := validate(t, "nrpt_set", ok); err != nil {
			t.Errorf("a good set of parameters: %v", err)
		}
	}
}

func TestConnectionSecurityParameters(t *testing.T) {
	why := `"reason":"Authenticate server traffic between domain computers"`
	c := catalog(t)
	set, _ := c.Lookup("group_policy.ipsec_set")
	good := map[string]any{"id": gpoID, "displayName": "Servers talk to each other", "inbound": "Require", "outbound": "Request", "remoteAddress": "10.0.0.0/24", "auth": "KerberosComputer"}
	if err := set.Check(good); err != nil {
		t.Fatalf("a good rule: %v", err)
	}
	all := map[string]any{"id": gpoID, "displayName": "Everything", "inbound": "Require", "outbound": "Require"}
	if err := set.Check(all); err == nil {
		t.Error("a rule that requires authentication for all traffic was accepted without being confirmed")
	}
	all["acknowledgeAllTraffic"] = true
	if err := set.Check(all); err != nil {
		t.Errorf("a confirmed rule: %v", err)
	}
	anyAddr := map[string]any{"id": gpoID, "displayName": "x", "inbound": "Require", "remoteAddress": "Any"}
	if err := set.Check(anyAddr); err == nil {
		t.Error("remote address Any counts as a scope")
	}
	for name, p := range map[string]map[string]any{
		"ports without a protocol": {"id": gpoID, "displayName": "x", "protocol": "ICMPv4", "localPort": "80"},
		"new rule without a name":  {"id": gpoID, "inbound": "Request"},
	} {
		if err := set.Check(p); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	for name, bad := range map[string]string{
		"mode":     `{"id":"` + gpoID + `","displayName":"x","mode":"Tunnel",` + why + `}`,
		"security": `{"id":"` + gpoID + `","displayName":"x","inbound":"Always",` + why + `}`,
		"address":  `{"id":"` + gpoID + `","displayName":"x","remoteAddress":"1.1.1.1; calc",` + why + `}`,
		"auth":     `{"id":"` + gpoID + `","displayName":"x","auth":"Certificate",` + why + `}`,
	} {
		if err := validate(t, "ipsec_set", bad); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestDelegationParameters(t *testing.T) {
	why := `"reason":"Let the helpdesk edit this GPO"`
	sid := "S-1-5-21-1-2-3-1105"
	if err := validate(t, "perm_set", `{"id":"`+gpoID+`","trustee":"`+sid+`","level":"GpoEdit",`+why+`}`); err != nil {
		t.Errorf("a delegation change: %v", err)
	}
	for name, bad := range map[string]string{
		"a level that is not one":  `{"id":"` + gpoID + `","trustee":"` + sid + `","level":"FullControl",` + why + `}`,
		"None goes through remove": `{"id":"` + gpoID + `","trustee":"` + sid + `","level":"None",` + why + `}`,
		"a trustee that is no SID": `{"id":"` + gpoID + `","trustee":"CORP\\helpdesk","level":"GpoEdit",` + why + `}`,
		"no reason":                `{"id":"` + gpoID + `","trustee":"` + sid + `","level":"GpoEdit"}`,
		"remove without the name":  `{"id":"` + gpoID + `","trustee":"` + sid + `",` + why + `}`,
	} {
		action := "perm_set"
		if strings.HasPrefix(name, "remove") {
			action = "perm_remove"
		}
		if err := validate(t, action, bad); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

// The scripts keep the guards that a request made by hand could not get past (the server's checks are not the only ones).
func TestDelegationScriptsKeepTheirSafeguards(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"perm_set", "perm_remove"} {
		a, _ := c.Lookup("group_policy." + name)
		for _, want := range []string{"Test-KeepsFullControl", "Test-SomeoneElseOwns", "Test-AppliesToSomeone", "Save-GpoBackup", "Assert-Versions"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s lost %s", name, want)
			}
		}
	}
	for _, name := range []string{"qos_set", "qos_remove", "nrpt_set", "nrpt_remove", "ipsec_set", "ipsec_remove"} {
		a, _ := c.Lookup("group_policy." + name)
		if !strings.Contains(a.Script, "Save-GpoBackup") || !strings.Contains(a.Script, "Assert-Versions") {
			t.Errorf("%s makes no backup or version check", name)
		}
		// A GPO is changed through its cmdlets; no script of these areas writes a file (ADR-0083: never directly to SYSVOL).
		for _, banned := range []string{"Set-Content", "Out-File", "Add-Content", "WriteAllText", "WriteAllBytes", "Copy-Item", "New-Item"} {
			if strings.Contains(a.Script, banned) && name != "" && !strings.Contains(a.Script, "Get-StagingBase") {
				t.Errorf("%s uses %s", name, banned)
			}
		}
	}
}
