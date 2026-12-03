package dhcp

import (
	"encoding/json"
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
