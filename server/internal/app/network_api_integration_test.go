//go:build integration

package app_test

import (
	"net/http"
	"testing"
)

// TestNetworkDocumentationAPI drives the network documentation through the
// console API (ADR-0066, slice 5).
func TestNetworkDocumentationAPI(t *testing.T) {
	h := newHarness(t, false)
	admin, _ := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ"}, &hq)

	var vlan struct {
		ID     string `json:"id"`
		Number int    `json:"number"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/vlans", map[string]any{"siteId": hq.ID, "number": 10, "name": "Servers"}, &vlan)
	wantStatus(t, admin.do("POST", "/api/v1/organizations/"+acme+"/vlans", map[string]any{"siteId": hq.ID, "number": 10, "name": "Again"}), http.StatusConflict, "vlan_exists")
	wantStatus(t, admin.do("POST", "/api/v1/organizations/"+acme+"/vlans", map[string]any{"siteId": hq.ID, "number": 5000, "name": "Big"}), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusOK, "PUT", "/api/v1/vlans/"+vlan.ID, map[string]any{"number": 11, "name": "Servers"}, &vlan)
	if vlan.Number != 11 {
		t.Fatalf("vlan %+v", vlan)
	}

	var sn struct {
		ID         string   `json:"id"`
		CIDR       string   `json:"cidr"`
		VLANNumber *int     `json:"vlanNumber"`
		DNSServers []string `json:"dnsServers"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/subnets", map[string]any{
		"siteId": hq.ID, "cidr": "192.168.10.0/24", "vlanId": vlan.ID, "gateway": "192.168.10.1", "dnsServers": []string{"192.168.10.2"}, "addressing": "static"}, &sn)
	if sn.CIDR != "192.168.10.0/24" || sn.VLANNumber == nil || *sn.VLANNumber != 11 || len(sn.DNSServers) != 1 {
		t.Fatalf("subnet %+v", sn)
	}
	wantStatus(t, admin.do("POST", "/api/v1/organizations/"+acme+"/subnets", map[string]any{"siteId": hq.ID, "cidr": "192.168.10.9/24", "addressing": "static"}), http.StatusUnprocessableEntity, "validation_failed")
	admin.expect(http.StatusOK, "PUT", "/api/v1/subnets/"+sn.ID, map[string]any{"cidr": "192.168.10.0/24", "name": "Servers", "addressing": "static"}, &sn)

	var p struct {
		ID      string `json:"id"`
		Address string `json:"address"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/ip-assignments", map[string]any{
		"subnetId": sn.ID, "address": "192.168.10.20", "kind": "static", "description": "Printer"}, &p)
	wantStatus(t, admin.do("POST", "/api/v1/organizations/"+acme+"/ip-assignments", map[string]any{"subnetId": sn.ID, "address": "192.168.10.20", "kind": "static", "description": "Again"}), http.StatusConflict, "address_taken")
	admin.expect(http.StatusOK, "PUT", "/api/v1/ip-assignments/"+p.ID, map[string]any{"address": "192.168.10.21", "kind": "reserved", "description": "Spare"}, &p)
	if p.Address != "192.168.10.21" {
		t.Fatalf("assignment %+v", p)
	}

	var list struct {
		Items []map[string]any `json:"items"`
	}
	for _, path := range []string{"vlans", "subnets", "ip-assignments", "internet-connections"} {
		admin.expect(http.StatusOK, "GET", "/api/v1/organizations/"+acme+"/"+path+"?siteId="+hq.ID, nil, &list)
		want := 1
		if path == "internet-connections" {
			want = 0
		}
		if len(list.Items) != want {
			t.Errorf("%s: %d items, want %d", path, len(list.Items), want)
		}
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/organizations/"+acme+"/ip-assignments?subnetId="+sn.ID, nil, &list)
	admin.expect(http.StatusOK, "GET", "/api/v1/subnets/"+sn.ID+"/devices", nil, &list)
	wantStatus(t, admin.do("GET", "/api/v1/organizations/"+acme+"/vlans?siteId=nonsense", nil), http.StatusUnprocessableEntity, "")
	wantStatus(t, admin.do("PUT", "/api/v1/assets/"+sn.ID+"/internet-connection", map[string]any{"provider": "x"}), http.StatusNotFound, "")

	// The site cannot be deleted without confirming what it holds.
	r := admin.do("DELETE", "/api/v1/sites/"+hq.ID, nil)
	wantStatus(t, r, http.StatusConflict, "documentation_exists")

	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/ip-assignments/"+p.ID, nil, nil)
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/subnets/"+sn.ID, nil, nil)
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/vlans/"+vlan.ID, nil, nil)
}
