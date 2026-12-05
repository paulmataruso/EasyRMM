package dhcp

import (
	"encoding/json"
	"strings"
	"testing"
)

// The output shapes of failover_list as the script writes them. No computer
// with the DHCP role and a relationship was available, so these are made by
// hand from Get-DhcpServerv4Failover's documented properties, not real output.
func TestFailoverListParses(t *testing.T) {
	c := catalog(t)
	a, ok := c.Lookup("dhcp.failover_list")
	if !ok || a.Changes || a.Permission != "dhcp.view" {
		t.Fatalf("failover_list must be a dhcp.view read: %+v", a)
	}
	for name, out := range map[string]string{
		"none":         `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"relationships":[]},"error":null}`,
		"load balance": `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"relationships":[{"name":"dc1-dc2","mode":"LoadBalance","state":"Normal","primaryServer":"dc1.example.com","secondaryServer":"dc2.example.com","partnerServer":"dc2.example.com","serverRole":"","loadBalancePercent":50,"reservePercent":null,"maxClientLeadMinutes":60,"autoStateTransition":false,"authenticated":true,"scopeIds":["10.0.0.0","10.0.1.0"]}]},"error":null}`,
		"hot standby":  `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"relationships":[{"name":"a-b","mode":"HotStandby","state":"CommunicationInterrupted","primaryServer":"a","secondaryServer":"b","partnerServer":"b","serverRole":"Active","loadBalancePercent":null,"reservePercent":5,"maxClientLeadMinutes":60,"autoStateTransition":true,"authenticated":false,"scopeIds":[]}]},"error":null}`,
	} {
		res, err := a.ParseResult(out)
		if err != nil || !res.OK {
			t.Fatalf("%s: %v %+v", name, err, res)
		}
		var f Failovers
		if err := json.Unmarshal(res.Data, &f); err != nil {
			t.Fatalf("%s: %v", name, err)
		}
	}
}

func TestFailoverChangeGuards(t *testing.T) {
	ok := []string{
		`{"name":"dc1-dc2","partnerServer":"dc2.example.com","scopeIds":"10.0.0.0, 10.0.1.0","mode":"load_balance","loadBalancePercent":50}`,
		`{"name":"a b","partnerServer":"192.0.2.9","scopeIds":"10.0.0.0","mode":"hot_standby","serverRole":"active","reservePercent":5}`,
	}
	for _, p := range ok {
		if err := run(t, "dhcp.failover_create", p); err != nil {
			t.Errorf("%s: %v", p, err)
		}
	}
	bad := []string{
		`{"name":"x","partnerServer":"dc2;calc","scopeIds":"10.0.0.0","mode":"load_balance","loadBalancePercent":50}`,
		`{"name":"x","partnerServer":"dc2","scopeIds":"ten","mode":"load_balance","loadBalancePercent":50}`,
		`{"name":"x","partnerServer":"dc2","scopeIds":"","mode":"load_balance","loadBalancePercent":50}`,
		`{"name":"x","partnerServer":"dc2","scopeIds":"10.0.0.0","mode":"load_balance"}`,
		`{"name":"x","partnerServer":"dc2","scopeIds":"10.0.0.0","mode":"load_balance","loadBalancePercent":50,"reservePercent":5}`,
		`{"name":"x","partnerServer":"dc2","scopeIds":"10.0.0.0","mode":"hot_standby","reservePercent":5}`,
		`{"name":"x","partnerServer":"dc2","scopeIds":"10.0.0.0","mode":"hot_standby","serverRole":"active","reservePercent":5,"loadBalancePercent":50}`,
		`{"name":"$(x)","partnerServer":"dc2","scopeIds":"10.0.0.0","mode":"load_balance","loadBalancePercent":50}`,
	}
	for _, p := range bad {
		if err := run(t, "dhcp.failover_create", p); err == nil {
			t.Errorf("accepted %s", p)
		}
	}
	for _, a := range []string{"dhcp.failover_remove", "dhcp.failover_replicate"} {
		if err := run(t, a, `{"name":"dc1-dc2"}`); err != nil {
			t.Errorf("%s: %v", a, err)
		}
		if err := run(t, a, `{"name":"a;b"}`); err == nil {
			t.Errorf("%s accepted a bad name", a)
		}
	}
}

// A grant made just now does not show in the Kerberos tickets the computer already holds, and the operator cannot purge them from the
// console: when the partner refuses, the script clears the SYSTEM logon session's tickets once and repeats the call. Only a second
// refusal is reported, and its message no longer asks for a restart.
func TestFailoverActionsPurgeTicketsOnceAndRetry(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"failover_create", "failover_remove", "failover_replicate"} {
		a, _ := c.Lookup("dhcp." + name)
		s := a.Script
		for _, want := range []string{"klist.exe -li 0x3e7 purge", "function Clear-OwnTickets", "$fx_purged = $true", "if (Clear-OwnTickets) { continue }", "while ($true)"} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %s", name, want)
			}
		}
		if strings.Count(s, "Clear-OwnTickets") != 2 {
			t.Errorf("%s: the purge is called more than once, or never", name)
		}
		deny := strings.Index(s, "Test-PartnerDenied $_")
		purge := strings.Index(s, "if (-not $fx_purged)")
		report := strings.LastIndex(s, "'partner_access_denied'")
		if deny < 0 || purge < deny || report < purge {
			t.Errorf("%s: the order is wrong: %d %d %d", name, deny, purge, report)
		}
		if strings.Contains(s, "restarting this computer") {
			t.Errorf("%s still asks for a restart", name)
		}
	}
}

// Create, break and replicate each talk to the partner server as the computer account (the agent runs as SYSTEM), and
// a partner that refuses it gives PermissionDenied (WIN32 5). Each says so in a typed error that names the account and
// the group to put it in, not the bare exception type. The list reads only this server and has no such error.
func TestFailoverActionsNameTheGrantWhenThePartnerRefuses(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"failover_create", "failover_remove", "failover_replicate"} {
		a, _ := c.Lookup("dhcp." + name)
		for _, want := range []string{"'partner_access_denied'", "DHCP Administrators", "Test-PartnerDenied", "WIN32 5"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s does not carry %s", name, want)
			}
		}
	}
	if a, _ := c.Lookup("dhcp.failover_list"); strings.Contains(a.Script, "partner_access_denied") {
		t.Error("failover_list reads only this server and needs no partner error")
	}
}
