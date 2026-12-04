//go:build integration

package docs_test

import (
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/docs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func sp(s string) *string { return &s }

func (e *env) invalid(err error, field string) {
	e.t.Helper()
	var ae *apperr.Error
	if !errors.As(err, &ae) || ae.Kind != apperr.KindInvalid || (field != "" && ae.Fields[field] == "") {
		e.t.Errorf("want a validation error on %q, got %v", field, err)
	}
}

func TestNetworkDocumentation(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	tech := e.caller(rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: e.acme, SiteID: e.hq})
	ro := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	other := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})

	// VLANs: a number from 1 to 4094, once to a site.
	v10, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.hq, Number: 10, Name: "Servers", Notes: "Core\x00 servers"})
	if err != nil || v10.Number != 10 || v10.SiteName != "HQ" || v10.Notes != "Core servers" || !v10.CanManage {
		t.Fatalf("vlan = %+v %v", v10, err)
	}
	for _, in := range []docs.VLANInput{{SiteID: e.hq, Number: 0, Name: "x"}, {SiteID: e.hq, Number: 4095, Name: "x"}, {SiteID: e.hq, Number: 5, Name: " "}} {
		if _, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, in); err == nil {
			t.Errorf("accepted %+v", in)
		}
	}
	if _, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.hq, Number: 10, Name: "Again"}); !isConflict(err, "vlan_exists") {
		t.Errorf("duplicate VLAN: %v", err)
	}
	if _, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.branch, Number: 10, Name: "Servers"}); err != nil {
		t.Errorf("the same number at another site: %v", err)
	}
	// A site that is not the organization's is not found.
	if _, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.plant, Number: 1, Name: "x"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's site: %v", err)
	}

	// Subnets.
	sn, err := e.svc.CreateSubnet(e.ctx, admin, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "192.168.10.0/24", Name: "Servers", VLANID: &v10.ID,
		Gateway: sp("192.168.10.1"), DNSServers: []string{"192.168.10.2", "1.1.1.1"}, Addressing: "dhcp",
		DHCPRangeStart: sp("192.168.10.100"), DHCPRangeEnd: sp("192.168.10.200"), DHCPServerNote: "the firewall"})
	if err != nil {
		t.Fatal(err)
	}
	if sn.CIDR != "192.168.10.0/24" || *sn.VLANNumber != 10 || *sn.Gateway != "192.168.10.1" || len(sn.DNSServers) != 2 || *sn.DHCPRangeStart != "192.168.10.100" || sn.DHCPServerNote != "the firewall" {
		t.Fatalf("subnet = %+v", sn)
	}
	bad := []struct {
		field string
		in    docs.SubnetInput
	}{
		{"cidr", docs.SubnetInput{CIDR: "192.168.10.5/24", Addressing: "static"}},
		{"cidr", docs.SubnetInput{CIDR: "banana", Addressing: "static"}},
		{"cidr", docs.SubnetInput{CIDR: "::ffff:10.0.0.0/104", Addressing: "static"}},
		{"gateway", docs.SubnetInput{CIDR: "10.0.0.0/24", Gateway: sp("10.1.0.1"), Addressing: "static"}},
		{"gateway", docs.SubnetInput{CIDR: "10.0.0.0/24", Gateway: sp("nope"), Addressing: "static"}},
		{"dnsServers", docs.SubnetInput{CIDR: "10.0.0.0/24", DNSServers: []string{"x"}, Addressing: "static"}},
		{"dnsServers", docs.SubnetInput{CIDR: "10.0.0.0/24", DNSServers: strings.Split("1.1.1.1,1.1.1.2,1.1.1.3,1.1.1.4,1.1.1.5,1.1.1.6,1.1.1.7,1.1.1.8,1.1.1.9", ","), Addressing: "static"}},
		{"addressing", docs.SubnetInput{CIDR: "10.0.0.0/24", Addressing: "magic"}},
		{"dhcpRangeEnd", docs.SubnetInput{CIDR: "10.0.0.0/24", Addressing: "dhcp", DHCPRangeStart: sp("10.0.0.5")}},
		{"dhcpRangeEnd", docs.SubnetInput{CIDR: "10.0.0.0/24", Addressing: "dhcp", DHCPRangeStart: sp("10.0.0.50"), DHCPRangeEnd: sp("10.0.0.5")}},
		{"dhcpRangeStart", docs.SubnetInput{CIDR: "10.0.0.0/24", Addressing: "dhcp", DHCPRangeStart: sp("10.9.0.5"), DHCPRangeEnd: sp("10.9.0.9")}},
		{"dhcpServerNote", docs.SubnetInput{CIDR: "10.0.0.0/24", Addressing: "dhcp", DHCPServerAssetID: &v10.ID, DHCPServerNote: "x"}},
	}
	for _, tc := range bad {
		tc.in.SiteID = e.hq
		_, err := e.svc.CreateSubnet(e.ctx, admin, e.acme, tc.in)
		e.invalid(err, tc.field)
	}
	if _, err := e.svc.CreateSubnet(e.ctx, admin, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "192.168.10.0/24", Addressing: "static"}); !isConflict(err, "subnet_exists") {
		t.Errorf("duplicate subnet: %v", err)
	}
	// A VLAN of another site cannot be named.
	vb, _ := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.branch, Number: 20, Name: "Branch"})
	if _, err := e.svc.CreateSubnet(e.ctx, admin, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "10.20.0.0/24", VLANID: &vb.ID, Addressing: "static"}); err == nil {
		t.Error("a VLAN of another site was accepted")
	}
	v6, err := e.svc.CreateSubnet(e.ctx, admin, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "2001:db8:1::/64", Gateway: sp("2001:db8:1::1"), Addressing: "static"})
	if err != nil || v6.CIDR != "2001:db8:1::/64" {
		t.Fatalf("IPv6 subnet = %+v %v", v6, err)
	}

	// Address assignments.
	asset := e.asset(e.hq, e.acme)
	p, err := e.svc.CreateAssignment(e.ctx, admin, docs.AssignmentInput{SubnetID: sn.ID, Address: "192.168.10.20", Kind: "static", AssetID: &asset})
	if err != nil || p.Address != "192.168.10.20" || p.AssetName != "Router" || p.SubnetCIDR != "192.168.10.0/24" {
		t.Fatalf("assignment = %+v %v", p, err)
	}
	if _, err := e.svc.CreateAssignment(e.ctx, admin, docs.AssignmentInput{SubnetID: sn.ID, Address: "192.168.10.20", Kind: "reserved", Description: "printer"}); !isConflict(err, "address_taken") {
		t.Errorf("duplicate address: %v", err)
	}
	for _, in := range []docs.AssignmentInput{
		{SubnetID: sn.ID, Address: "192.168.99.1", Kind: "static", Description: "x"},
		{SubnetID: sn.ID, Address: "nope", Kind: "static", Description: "x"},
		{SubnetID: sn.ID, Address: "192.168.10.30", Kind: "weird", Description: "x"},
		{SubnetID: sn.ID, Address: "192.168.10.30", Kind: "static"},
	} {
		_, err := e.svc.CreateAssignment(e.ctx, admin, in)
		var ae *apperr.Error
		if !errors.As(err, &ae) || ae.Kind != apperr.KindInvalid {
			t.Errorf("accepted %+v: %v", in, err)
		}
	}
	// An asset of another organization cannot be named: the database refuses it.
	foreign := e.asset(e.plant, e.globex)
	if _, err := e.svc.CreateAssignment(e.ctx, admin, docs.AssignmentInput{SubnetID: sn.ID, Address: "192.168.10.31", Kind: "static", AssetID: &foreign}); err == nil {
		t.Error("another organization's asset was accepted")
	}
	// The subnet's network cannot move away from an address in it.
	if _, err := e.svc.UpdateSubnet(e.ctx, admin, sn.ID, docs.SubnetInput{CIDR: "10.5.0.0/24", Addressing: "static"}); !isConflict(err, "assignments_outside") {
		t.Errorf("moving the network under an address: %v", err)
	}
	up, err := e.svc.UpdateAssignment(e.ctx, admin, p.ID, docs.AssignmentInput{Address: "192.168.10.21", Kind: "reserved", Description: "spare"})
	if err != nil || up.Address != "192.168.10.21" || up.AssetID != nil {
		t.Fatalf("updated = %+v %v", up, err)
	}
	if _, err := e.svc.UpdateAssignment(e.ctx, admin, p.ID, docs.AssignmentInput{Address: "10.9.9.9", Kind: "static", Description: "x"}); err == nil {
		t.Error("moved an address out of its subnet")
	}
	list, err := e.svc.ListAssignments(e.ctx, admin, e.acme, nil, &sn.ID)
	if err != nil || len(list) != 1 {
		t.Fatalf("assignments = %v %v", list, err)
	}
	subs, _ := e.svc.ListSubnets(e.ctx, admin, e.acme, &e.hq)
	if len(subs) != 2 || subs[0].Assigned+subs[1].Assigned != 1 {
		t.Errorf("subnets = %+v", subs)
	}
	_, _ = e.svc.CreateSubnet(e.ctx, admin, e.acme, docs.SubnetInput{SiteID: e.branch, CIDR: "10.7.0.0/24", Addressing: "static"})
	all, _ := e.svc.ListSubnets(e.ctx, admin, e.acme, nil)
	one, _ := e.svc.ListSubnets(e.ctx, admin, e.acme, &e.branch)
	if len(all) != 3 || len(one) != 1 {
		t.Errorf("subnets: %d in all, %d at the branch", len(all), len(one))
	}

	// Who sees and changes what.
	if _, err := e.svc.ListSubnets(e.ctx, ro, e.acme, nil); err != nil {
		t.Errorf("read-only list: %v", err)
	}
	if _, err := e.svc.CreateSubnet(e.ctx, ro, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "10.30.0.0/24", Addressing: "static"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only create: %v", err)
	}
	if err := e.svc.DeleteVLAN(e.ctx, ro, v10.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only delete: %v", err)
	}
	if _, err := e.svc.ListSubnets(e.ctx, other, e.acme, nil); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's list: %v", err)
	}
	if err := e.svc.DeleteSubnet(e.ctx, other, sn.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's delete: %v", err)
	}
	// A site-scoped technician sees and changes their site only.
	techSubs, err := e.svc.ListSubnets(e.ctx, tech, e.acme, nil)
	if err != nil || len(techSubs) != 2 {
		t.Errorf("site-scoped list = %d %v", len(techSubs), err)
	}
	if _, err := e.svc.CreateSubnet(e.ctx, tech, e.acme, docs.SubnetInput{SiteID: e.branch, CIDR: "10.31.0.0/24", Addressing: "static"}); err == nil {
		t.Error("a site-scoped technician changed another site")
	}
	if _, err := e.svc.CreateSubnet(e.ctx, tech, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "10.32.0.0/24", Addressing: "static"}); err != nil {
		t.Errorf("a site-scoped technician at their site: %v", err)
	}

	// Deleting a VLAN leaves its subnet with none; a subnet takes its addresses.
	if err := e.svc.DeleteVLAN(e.ctx, admin, v10.ID); err != nil {
		t.Fatal(err)
	}
	if got, _ := e.svc.ListSubnets(e.ctx, admin, e.acme, &e.hq); got[0].VLANID != nil && got[1].VLANID != nil {
		t.Errorf("a deleted VLAN is still named: %+v", got)
	}
	if err := e.svc.DeleteSubnet(e.ctx, admin, sn.ID); err != nil {
		t.Fatal(err)
	}
	if n := e.count(`SELECT count(*) FROM ip_assignments`); n != 0 {
		t.Errorf("%d addresses left", n)
	}

	// The audit records carry identifiers and sizes, never addresses or names.
	for _, en := range e.entries("") {
		if !strings.HasPrefix(en.Action, "network_") && !strings.HasPrefix(en.Action, "ip_assignment") {
			continue
		}
		for k, v := range en.Details {
			s, _ := v.(string)
			if strings.Contains(s, "192.168") || strings.Contains(s, "Servers") || strings.Contains(s, "firewall") {
				t.Errorf("%s record holds typed text in %s: %v", en.Action, k, v)
			}
		}
	}
	if n := len(e.entries("network_subnet.create")); n < 3 {
		t.Errorf("%d subnet create records", n)
	}
	if n := len(e.entries("ip_assignment")); n != 2 {
		t.Errorf("%d assignment records, want 2 (create and update; the subnet took the address with it)", n)
	}
}

func docsSiteCounts(e *env, site uuid.UUID) (docs.Counts, error) {
	var c docs.Counts
	err := e.db.ReadTx(e.ctx, database.System, func(tx pgx.Tx) error {
		var err error
		c, err = docs.SiteCounts(e.ctx, tx, site)
		return err
	})
	return c, err
}

func isConflict(err error, code string) bool {
	var ae *apperr.Error
	return errors.As(err, &ae) && ae.Kind == apperr.KindConflict && ae.Code == code
}

func TestNetworkTriggerAndCounts(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	sn, err := e.svc.CreateSubnet(e.ctx, admin, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "10.0.0.0/24", Addressing: "static"})
	if err != nil {
		t.Fatal(err)
	}
	// Whatever the server asks, the database keeps an address in its subnet
	// and a link inside one organization.
	su := e.super()
	if _, err := su.Exec(e.ctx, `INSERT INTO ip_assignments (organization_id, site_id, subnet_id, address, description) VALUES ($1, $2, $3, '10.9.9.9', 'x')`, e.acme, e.hq, sn.ID); err == nil {
		t.Error("the database took an address outside its subnet")
	}
	if _, err := su.Exec(e.ctx, `INSERT INTO ip_assignments (organization_id, site_id, subnet_id, address, description) VALUES ($1, $2, $3, '10.0.0.0/24', 'x')`, e.globex, e.plant, sn.ID); err == nil {
		t.Error("the database took an address with a network mask or another organization's subnet")
	}
	if _, err := e.svc.CreateVLAN(e.ctx, admin, e.acme, docs.VLANInput{SiteID: e.hq, Number: 7, Name: "x"}); err != nil {
		t.Fatal(err)
	}
	if _, err := e.svc.CreateAssignment(e.ctx, admin, docs.AssignmentInput{SubnetID: sn.ID, Address: "10.0.0.5", Kind: "static", Description: "x"}); err != nil {
		t.Fatal(err)
	}
	c, err := docsSiteCounts(e, e.hq)
	if err != nil || c["vlans"] != 1 || c["subnets"] != 1 || c["addresses"] != 1 || c.String() != "1 VLAN, 1 subnet and 1 address" {
		t.Errorf("counts = %v (%q) %v", c, c.String(), err)
	}
}

func TestInternetConnections(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	ro := e.caller(rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: e.acme})
	su := e.super()
	var link, router uuid.UUID
	if err := su.QueryRow(e.ctx, `INSERT INTO assets (organization_id, site_id, kind, name) VALUES ($1, $2, 'internet_connection', 'Fiber line') RETURNING id`, e.acme, e.hq).Scan(&link); err != nil {
		t.Fatal(err)
	}
	router = e.asset(e.hq, e.acme)

	// Every internet connection is listed, with or without fields.
	list, err := e.svc.ListConnections(e.ctx, admin, e.acme, nil)
	if err != nil || len(list) != 1 || list[0].AssetName != "Fiber line" || list[0].Provider != "" || len(list[0].StaticAddresses) != 0 {
		t.Fatalf("connections = %+v %v", list, err)
	}
	down, up := int64(500_000), int64(100_000)
	in := docs.ConnectionInput{Provider: "Example Telecom", CircuitID: "CKT-1", AccountNumber: "12345", BandwidthDownKbps: &down, BandwidthUpKbps: &up,
		StaticAddresses: []string{"203.0.113.10", "203.0.113.11"}, ContractEnd: sp("2028-03-31")}
	got, err := e.svc.SetConnection(e.ctx, admin, link, in)
	if err != nil || got.Provider != "Example Telecom" || *got.BandwidthDownKbps != 500_000 || len(got.StaticAddresses) != 2 || *got.ContractEnd != "2028-03-31" || !got.CanManage {
		t.Fatalf("connection = %+v %v", got, err)
	}
	in.Provider = "Other Telecom"
	if got, err = e.svc.SetConnection(e.ctx, admin, link, in); err != nil || got.Provider != "Other Telecom" {
		t.Fatalf("replaced = %+v %v", got, err)
	}
	for _, bad := range []docs.ConnectionInput{
		{StaticAddresses: []string{"nope"}}, {ContractEnd: sp("soon")}, {BandwidthUpKbps: func() *int64 { n := int64(-1); return &n }()},
		{Provider: strings.Repeat("p", 201)},
	} {
		if _, err := e.svc.SetConnection(e.ctx, admin, link, bad); err == nil {
			t.Errorf("accepted %+v", bad)
		}
	}
	// Only an internet connection has these fields; read-only people read.
	if _, err := e.svc.SetConnection(e.ctx, admin, router, in); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("a router's connection fields: %v", err)
	}
	if _, err := e.svc.SetConnection(e.ctx, ro, link, in); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only set: %v", err)
	}
	if l, err := e.svc.ListConnections(e.ctx, ro, e.acme, &e.hq); err != nil || len(l) != 1 || l[0].CanManage {
		t.Errorf("read-only list = %+v %v", l, err)
	}
	if n := len(e.entries("asset.connection_update")); n != 2 {
		t.Errorf("%d records", n)
	}
}

func TestSubnetDevices(t *testing.T) {
	e := newEnv(t)
	admin := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.acme})
	su := e.super()
	device := func(org, site uuid.UUID, name, inventory string) {
		var id uuid.UUID
		if err := su.QueryRow(e.ctx, `INSERT INTO devices (organization_id, site_id, name) VALUES ($1, $2, $3) RETURNING id`, org, site, name).Scan(&id); err != nil {
			t.Fatal(err)
		}
		if _, err := su.Exec(e.ctx, `INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), $2::jsonb)`, id, inventory); err != nil {
			t.Fatal(err)
		}
	}
	device(e.acme, e.hq, "srv1", `{"interfaces":[{"name":"eth0","mac":"aa:bb","addresses":["192.168.10.5/24","fe80::1/64"]},{"name":"eth1","mac":"cc:dd","addresses":["10.1.1.1/8"]}],
		"gateways":["192.168.10.1"],"dnsServers":["192.168.10.2"]}`)
	device(e.acme, e.branch, "srv2", `{"interfaces":[{"name":"ens3","mac":"ee:ff","addresses":["192.168.10.77/24","192.168.10.78/24"]}]}`)
	device(e.acme, e.hq, "nodata", `{"interfaces":null}`)
	device(e.acme, e.hq, "broken", `{"interfaces":[{"name":"x","addresses":["not an address"]}]}`)
	device(e.globex, e.plant, "other-org", `{"interfaces":[{"name":"eth0","mac":"11","addresses":["192.168.10.9/24"]}]}`)
	sn, err := e.svc.CreateSubnet(e.ctx, admin, e.acme, docs.SubnetInput{SiteID: e.hq, CIDR: "192.168.10.0/24", Addressing: "static"})
	if err != nil {
		t.Fatal(err)
	}
	devs, err := e.svc.SubnetDevices(e.ctx, admin, sn.ID)
	if err != nil || len(devs) != 2 {
		t.Fatalf("devices = %+v %v", devs, err)
	}
	if devs[0].Name != "srv1" || devs[0].Interface != "eth0" || devs[0].Addresses[0] != "192.168.10.5" || len(devs[0].Addresses) != 1 ||
		devs[0].Gateways[0] != "192.168.10.1" || devs[0].DNSServers[0] != "192.168.10.2" || devs[0].SiteName != "HQ" {
		t.Errorf("srv1 = %+v", devs[0])
	}
	if devs[1].Name != "srv2" || len(devs[1].Addresses) != 2 || devs[1].SiteName != "Branch" || devs[1].Gateways == nil {
		t.Errorf("srv2 = %+v", devs[1])
	}
	// Nothing is stored: a change in the inventory shows at once.
	if _, err := su.Exec(e.ctx, `UPDATE device_inventory SET data = '{"interfaces":[]}' WHERE data->'interfaces'->0->>'name' = 'ens3'`); err != nil {
		t.Fatal(err)
	}
	if devs, _ = e.svc.SubnetDevices(e.ctx, admin, sn.ID); len(devs) != 1 {
		t.Errorf("after the change: %+v", devs)
	}
	other := e.caller(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: e.globex})
	if _, err := e.svc.SubnetDevices(e.ctx, other, sn.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization: %v", err)
	}
}
