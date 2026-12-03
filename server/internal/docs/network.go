package docs

import (
	"context"
	"errors"
	"fmt"
	"net/netip"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Network documentation (ADR-0066, slice 5): VLANs, subnets and address
// assignments at a site, and the built-in fields of an internet connection.
// The addresses of managed devices are read from their inventory, never
// copied: nothing is stored, so nothing goes stale.

// Limits per site.
const (
	MaxVLANsPerSite   = 4094
	MaxSubnetsPerSite = 1000
	MaxAssignments    = 5000
	MaxDNSServers     = 8
)

// ---------------------------------------------------------------------------
// Shared
// ---------------------------------------------------------------------------

// siteOrg finds a site's organization, or NotFound for a site the caller
// cannot see.
func (s *Service) siteOrg(ctx context.Context, c access.Caller, site uuid.UUID) (uuid.UUID, error) {
	var org uuid.UUID
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id FROM sites WHERE id = $1`, site).Scan(&org)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return uuid.Nil, apperr.NotFound()
	}
	return org, err
}

// manageSite finds the site's organization and checks doc.manage there.
func (s *Service) manageSite(ctx context.Context, c access.Caller, site uuid.UUID) (uuid.UUID, error) {
	org, err := s.siteOrg(ctx, c, site)
	if err != nil {
		return uuid.Nil, err
	}
	if err := c.Require(rbac.PermDocView, rbac.Site(org, site)); err != nil {
		return uuid.Nil, err
	}
	return org, c.Require(rbac.PermDocManage, rbac.Site(org, site))
}

// networkRow is where a network row is, found by its ID.
type networkRow struct {
	org, site uuid.UUID
}

// find reads the organization and site of a row of table by ID, and checks
// doc.view there. table is one of the package's own names, never input.
func (s *Service) find(ctx context.Context, c access.Caller, table string, id uuid.UUID) (networkRow, error) {
	var r networkRow
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM `+table+` WHERE id = $1`, id).Scan(&r.org, &r.site)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return r, apperr.NotFound()
	}
	if err != nil {
		return r, err
	}
	return r, c.Require(rbac.PermDocView, rbac.Site(r.org, r.site))
}

// findManage is find with doc.manage.
func (s *Service) findManage(ctx context.Context, c access.Caller, table string, id uuid.UUID) (networkRow, error) {
	r, err := s.find(ctx, c, table, id)
	if err != nil {
		return r, err
	}
	return r, c.Require(rbac.PermDocManage, rbac.Site(r.org, r.site))
}

func networkEvent(c access.Caller, action, target string, r networkRow, id uuid.UUID, details map[string]any) audit.Event {
	return audit.Event{Actor: c.Actor, Action: action, Outcome: audit.Success, OrganizationID: r.org, SiteID: r.site,
		TargetType: target, TargetID: id.String(), Details: details}
}

func cleanNote(s string) string { return CleanText(s) }

// canManageSite is whether the caller manages documentation at a site.
func canManageSite(c access.Caller, org, site uuid.UUID) bool {
	return c.Can(rbac.PermDocManage, rbac.Site(org, site))
}

// listScope reads an organization (and one of its sites, when given) in
// the caller's scope and checks doc.view; it returns the organization-wide
// view check result for filtering. A caller who sees only some sites is
// shown those, by row-level security.
func (s *Service) listScope(ctx context.Context, c access.Caller, org uuid.UUID, site *uuid.UUID) error {
	if err := s.visibleLevel(ctx, c, org, site); err != nil {
		return err
	}
	if site != nil {
		return c.Require(rbac.PermDocView, rbac.Site(org, *site))
	}
	if !c.CanInOrg(rbac.PermDocView, org) && !c.Can(rbac.PermDocView, rbac.Org(org)) {
		return apperr.Forbidden()
	}
	return nil
}

// parseAddr reads one address, refusing a zone ("fe80::1%eth0") or text.
func parseAddr(field, s string) (netip.Addr, error) {
	a, err := netip.ParseAddr(strings.TrimSpace(s))
	if err != nil || a.Zone() != "" {
		return netip.Addr{}, apperr.Invalid(field, "Enter an IP address such as 192.168.1.1.")
	}
	return a.Unmap(), nil
}

func optAddr(field string, s *string) (*netip.Addr, error) {
	if s == nil || strings.TrimSpace(*s) == "" {
		return nil, nil
	}
	a, err := parseAddr(field, *s)
	if err != nil {
		return nil, err
	}
	return &a, nil
}

func mapNetworkError(err error, uniqueCode, uniqueMsg string) error {
	switch {
	case database.IsUniqueViolation(err):
		return apperr.Conflict(uniqueCode, uniqueMsg)
	case database.IsForeignKeyViolation(err):
		return apperr.Invalid("reference", "That VLAN, asset or subnet is not in this organization or site.")
	}
	return err
}

// ---------------------------------------------------------------------------
// VLANs
// ---------------------------------------------------------------------------

// VLAN is a virtual network at a site.
type VLAN struct {
	ID             uuid.UUID `json:"id"`
	OrganizationID uuid.UUID `json:"organizationId"`
	SiteID         uuid.UUID `json:"siteId"`
	SiteName       string    `json:"siteName"`
	Number         int       `json:"number"`
	Name           string    `json:"name"`
	Notes          string    `json:"notes"`
	CanManage      bool      `json:"canManage"`
}

// VLANInput makes or replaces a VLAN. SiteID is read only when making one.
type VLANInput struct {
	SiteID uuid.UUID `json:"siteId"`
	Number int       `json:"number"`
	Name   string    `json:"name"`
	Notes  string    `json:"notes"`
}

func (in *VLANInput) check() error {
	in.Name, in.Notes = CleanLine(in.Name), cleanNote(in.Notes)
	f := apperr.Fields{}
	f.Check(in.Number >= 1 && in.Number <= 4094, "number", "A VLAN number is from 1 to 4094.")
	f.Check(in.Name != "" && !tooLong(in.Name, MaxNameLength), "name", "Give the VLAN a name of up to 200 characters.")
	f.Check(!tooLong(in.Notes, 4000), "notes", "Notes can be up to 4,000 characters.")
	return f.Err()
}

const vlanSelect = `SELECT v.id, v.organization_id, v.site_id, s.name, v.vlan_number, v.name, v.notes
	FROM network_vlans v JOIN sites s ON s.id = v.site_id`

func scanVLAN(row pgx.Row) (VLAN, error) {
	var v VLAN
	err := row.Scan(&v.ID, &v.OrganizationID, &v.SiteID, &v.SiteName, &v.Number, &v.Name, &v.Notes)
	return v, err
}

// ListVLANs lists an organization's VLANs, or one site's, by site name and
// number. A caller who sees only some sites is shown those.
func (s *Service) ListVLANs(ctx context.Context, c access.Caller, org uuid.UUID, site *uuid.UUID) ([]VLAN, error) {
	if err := s.listScope(ctx, c, org, site); err != nil {
		return nil, err
	}
	var out []VLAN
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, vlanSelect+` WHERE v.organization_id = $1 AND ($2::uuid IS NULL OR v.site_id = $2)
			ORDER BY s.name, v.vlan_number LIMIT 10000`, org, site)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			v, err := scanVLAN(rows)
			if err != nil {
				return err
			}
			v.CanManage = canManageSite(c, v.OrganizationID, v.SiteID)
			out = append(out, v)
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) getVLAN(ctx context.Context, c access.Caller, id uuid.UUID) (*VLAN, error) {
	var v VLAN
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		v, err = scanVLAN(tx.QueryRow(ctx, vlanSelect+` WHERE v.id = $1`, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, rbac.Site(v.OrganizationID, v.SiteID)); err != nil {
		return nil, err
	}
	v.CanManage = canManageSite(c, v.OrganizationID, v.SiteID)
	return &v, nil
}

// CreateVLAN adds a VLAN to a site.
func (s *Service) CreateVLAN(ctx context.Context, c access.Caller, org uuid.UUID, in VLANInput) (*VLAN, error) {
	siteOrgID, err := s.manageSite(ctx, c, in.SiteID)
	if err != nil {
		return nil, err
	}
	if siteOrgID != org {
		return nil, apperr.NotFound()
	}
	if err := in.check(); err != nil {
		return nil, err
	}
	var id uuid.UUID
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM network_vlans WHERE site_id = $1`, in.SiteID).Scan(&n); err != nil {
			return err
		}
		if n >= MaxVLANsPerSite {
			return apperr.Conflict("too_many_vlans", "This site already has 4,094 VLANs, the most there can be.")
		}
		if err := tx.QueryRow(ctx, `INSERT INTO network_vlans (organization_id, site_id, vlan_number, name, notes) VALUES ($1, $2, $3, $4, $5) RETURNING id`,
			org, in.SiteID, in.Number, in.Name, in.Notes).Scan(&id); err != nil {
			return err
		}
		r := networkRow{org, in.SiteID}
		return s.audit.Write(ctx, tx, networkEvent(c, "network_vlan.create", "network_vlan", r, id, map[string]any{"number": in.Number}))
	})
	if err != nil {
		return nil, mapNetworkError(err, "vlan_exists", "This site already has a VLAN with that number.")
	}
	return s.getVLAN(ctx, c, id)
}

// UpdateVLAN replaces a VLAN's number, name and notes.
func (s *Service) UpdateVLAN(ctx context.Context, c access.Caller, id uuid.UUID, in VLANInput) (*VLAN, error) {
	r, err := s.findManage(ctx, c, "network_vlans", id)
	if err != nil {
		return nil, err
	}
	if err := in.check(); err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE network_vlans SET vlan_number = $2, name = $3, notes = $4 WHERE id = $1`, id, in.Number, in.Name, in.Notes); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, networkEvent(c, "network_vlan.update", "network_vlan", r, id, map[string]any{"number": in.Number, "fields": []string{"number", "name", "notes"}}))
	})
	if err != nil {
		return nil, mapNetworkError(err, "vlan_exists", "This site already has a VLAN with that number.")
	}
	return s.getVLAN(ctx, c, id)
}

// DeleteVLAN removes a VLAN; subnets that named it are left with none.
func (s *Service) DeleteVLAN(ctx context.Context, c access.Caller, id uuid.UUID) error {
	r, err := s.findManage(ctx, c, "network_vlans", id)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var number int
		if err := tx.QueryRow(ctx, `DELETE FROM network_vlans WHERE id = $1 RETURNING vlan_number`, id).Scan(&number); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, networkEvent(c, "network_vlan.delete", "network_vlan", r, id, map[string]any{"number": number}))
	})
}

// ---------------------------------------------------------------------------
// Subnets
// ---------------------------------------------------------------------------

// Subnet is an address range at a site.
type Subnet struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         uuid.UUID  `json:"siteId"`
	SiteName       string     `json:"siteName"`
	CIDR           string     `json:"cidr"`
	Name           string     `json:"name"`
	VLANID         *uuid.UUID `json:"vlanId"`
	VLANNumber     *int       `json:"vlanNumber"`
	VLANName       string     `json:"vlanName,omitempty"`
	Gateway        *string    `json:"gateway"`
	DNSServers     []string   `json:"dnsServers"`
	Addressing     string     `json:"addressing"`
	DHCPRangeStart *string    `json:"dhcpRangeStart"`
	DHCPRangeEnd   *string    `json:"dhcpRangeEnd"`
	// DHCPServerAssetID names the asset that gives out the addresses;
	// DHCPServerNote says so in words when it is not an asset.
	DHCPServerAssetID   *uuid.UUID `json:"dhcpServerAssetId"`
	DHCPServerAssetName string     `json:"dhcpServerAssetName,omitempty"`
	DHCPServerNote      string     `json:"dhcpServerNote"`
	Notes               string     `json:"notes"`
	Assigned            int        `json:"assigned"`
	CanManage           bool       `json:"canManage"`
}

// SubnetInput makes or replaces a subnet. SiteID is read only when making one.
type SubnetInput struct {
	SiteID            uuid.UUID  `json:"siteId"`
	CIDR              string     `json:"cidr"`
	Name              string     `json:"name"`
	VLANID            *uuid.UUID `json:"vlanId"`
	Gateway           *string    `json:"gateway"`
	DNSServers        []string   `json:"dnsServers"`
	Addressing        string     `json:"addressing"`
	DHCPRangeStart    *string    `json:"dhcpRangeStart"`
	DHCPRangeEnd      *string    `json:"dhcpRangeEnd"`
	DHCPServerAssetID *uuid.UUID `json:"dhcpServerAssetId"`
	DHCPServerNote    string     `json:"dhcpServerNote"`
	Notes             string     `json:"notes"`
}

// subnetValues is a checked subnet, ready to store.
type subnetValues struct {
	prefix     netip.Prefix
	gateway    *netip.Addr
	dns        []netip.Addr
	start, end *netip.Addr
}

func (in *SubnetInput) check() (subnetValues, error) {
	in.CIDR = strings.TrimSpace(in.CIDR)
	in.Name, in.DHCPServerNote, in.Notes = CleanLine(in.Name), CleanLine(in.DHCPServerNote), cleanNote(in.Notes)
	var v subnetValues
	f := apperr.Fields{}
	p, err := netip.ParsePrefix(in.CIDR)
	switch {
	case err != nil || p.Addr().Zone() != "":
		f.Add("cidr", "Enter a network such as 192.168.1.0/24.")
	case p.Addr().Unmap() != p.Addr():
		f.Add("cidr", "Enter an IPv4 network as 192.168.1.0/24, not in IPv6 form.")
	case p != p.Masked():
		f.Add("cidr", fmt.Sprintf("%s has bits set after the network part. Use %s.", in.CIDR, p.Masked()))
	default:
		v.prefix = p
	}
	f.Check(!tooLong(in.Name, MaxNameLength), "name", "A name can be up to 200 characters.")
	f.Check(!tooLong(in.DHCPServerNote, 200), "dhcpServerNote", "This can be up to 200 characters.")
	f.Check(!tooLong(in.Notes, 4000), "notes", "Notes can be up to 4,000 characters.")
	if in.Addressing != "static" && in.Addressing != "dhcp" {
		f.Add("addressing", "Choose static or DHCP.")
	}
	within := func(field string, a *netip.Addr) {
		if a != nil && v.prefix.IsValid() && !v.prefix.Contains(*a) {
			f.Add(field, "This address is not in the subnet.")
		}
	}
	if v.gateway, err = optAddr("gateway", in.Gateway); err != nil {
		f.Add("gateway", "Enter an IP address such as 192.168.1.1.")
	}
	within("gateway", v.gateway)
	if len(in.DNSServers) > MaxDNSServers {
		f.Add("dnsServers", "List up to 8 DNS servers.")
	}
	for _, d := range in.DNSServers {
		a, err := parseAddr("dnsServers", d)
		if err != nil {
			f.Add("dnsServers", "Enter each DNS server as an IP address.")
			break
		}
		v.dns = append(v.dns, a)
	}
	if in.Addressing == "dhcp" {
		var e1, e2 error
		v.start, e1 = optAddr("dhcpRangeStart", in.DHCPRangeStart)
		v.end, e2 = optAddr("dhcpRangeEnd", in.DHCPRangeEnd)
		if e1 != nil {
			f.Add("dhcpRangeStart", "Enter an IP address such as 192.168.1.100.")
		}
		if e2 != nil {
			f.Add("dhcpRangeEnd", "Enter an IP address such as 192.168.1.200.")
		}
		if (v.start == nil) != (v.end == nil) {
			f.Add("dhcpRangeEnd", "Give both ends of the range, or neither.")
		} else if v.start != nil && v.end != nil && v.start.Compare(*v.end) > 0 {
			f.Add("dhcpRangeEnd", "The range ends before it starts.")
		}
		within("dhcpRangeStart", v.start)
		within("dhcpRangeEnd", v.end)
		if in.DHCPServerAssetID != nil && in.DHCPServerNote != "" {
			f.Add("dhcpServerNote", "Name the DHCP server as an asset or in words, not both.")
		}
	} else {
		in.DHCPServerAssetID, in.DHCPServerNote = nil, ""
	}
	return v, f.Err()
}

func addrsOrEmpty(as []netip.Addr) []netip.Addr {
	if as == nil {
		return []netip.Addr{}
	}
	return as
}

const subnetSelect = `SELECT n.id, n.organization_id, n.site_id, s.name, n.cidr::text, n.name, n.vlan_id, v.vlan_number, coalesce(v.name, ''),
	host(n.gateway), ARRAY(SELECT host(d) FROM unnest(n.dns_servers) d), n.addressing, host(n.dhcp_range_start), host(n.dhcp_range_end),
	n.dhcp_server_asset_id, coalesce(NULLIF(a.name, ''), a.kind, ''), n.dhcp_server_note, n.notes,
	(SELECT count(*) FROM ip_assignments p WHERE p.subnet_id = n.id)
	FROM network_subnets n JOIN sites s ON s.id = n.site_id
	LEFT JOIN network_vlans v ON v.id = n.vlan_id
	LEFT JOIN assets a ON a.id = n.dhcp_server_asset_id`

func scanSubnet(row pgx.Row) (Subnet, error) {
	var n Subnet
	err := row.Scan(&n.ID, &n.OrganizationID, &n.SiteID, &n.SiteName, &n.CIDR, &n.Name, &n.VLANID, &n.VLANNumber, &n.VLANName,
		&n.Gateway, &n.DNSServers, &n.Addressing, &n.DHCPRangeStart, &n.DHCPRangeEnd,
		&n.DHCPServerAssetID, &n.DHCPServerAssetName, &n.DHCPServerNote, &n.Notes, &n.Assigned)
	if n.DNSServers == nil {
		n.DNSServers = []string{}
	}
	return n, err
}

// ListSubnets lists an organization's subnets, or one site's, by site name
// and address.
func (s *Service) ListSubnets(ctx context.Context, c access.Caller, org uuid.UUID, site *uuid.UUID) ([]Subnet, error) {
	if err := s.listScope(ctx, c, org, site); err != nil {
		return nil, err
	}
	var out []Subnet
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, subnetSelect+` WHERE n.organization_id = $1 AND ($2::uuid IS NULL OR n.site_id = $2)
			ORDER BY s.name, n.cidr LIMIT 10000`, org, site)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			n, err := scanSubnet(rows)
			if err != nil {
				return err
			}
			n.CanManage = canManageSite(c, n.OrganizationID, n.SiteID)
			out = append(out, n)
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) getSubnet(ctx context.Context, c access.Caller, id uuid.UUID) (*Subnet, error) {
	var n Subnet
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		n, err = scanSubnet(tx.QueryRow(ctx, subnetSelect+` WHERE n.id = $1`, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, rbac.Site(n.OrganizationID, n.SiteID)); err != nil {
		return nil, err
	}
	n.CanManage = canManageSite(c, n.OrganizationID, n.SiteID)
	return &n, nil
}

func subnetDetails(in SubnetInput, v subnetValues) map[string]any {
	return map[string]any{"prefixLength": v.prefix.Bits(), "addressing": in.Addressing}
}

// CreateSubnet adds a subnet to a site.
func (s *Service) CreateSubnet(ctx context.Context, c access.Caller, org uuid.UUID, in SubnetInput) (*Subnet, error) {
	siteOrgID, err := s.manageSite(ctx, c, in.SiteID)
	if err != nil {
		return nil, err
	}
	if siteOrgID != org {
		return nil, apperr.NotFound()
	}
	v, err := in.check()
	if err != nil {
		return nil, err
	}
	var id uuid.UUID
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM network_subnets WHERE site_id = $1`, in.SiteID).Scan(&n); err != nil {
			return err
		}
		if n >= MaxSubnetsPerSite {
			return apperr.Conflict("too_many_subnets", "This site already has 1,000 subnets, the most one site can have.")
		}
		if err := tx.QueryRow(ctx, `INSERT INTO network_subnets (organization_id, site_id, cidr, name, vlan_id, gateway, dns_servers, addressing,
			dhcp_range_start, dhcp_range_end, dhcp_server_asset_id, dhcp_server_note, notes)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13) RETURNING id`,
			org, in.SiteID, v.prefix.String(), in.Name, in.VLANID, v.gateway, addrsOrEmpty(v.dns), in.Addressing,
			v.start, v.end, in.DHCPServerAssetID, in.DHCPServerNote, in.Notes).Scan(&id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, networkEvent(c, "network_subnet.create", "network_subnet", networkRow{org, in.SiteID}, id, subnetDetails(in, v)))
	})
	if err != nil {
		return nil, mapNetworkError(err, "subnet_exists", "This site already has that subnet.")
	}
	return s.getSubnet(ctx, c, id)
}

// UpdateSubnet replaces a subnet's details. Its network (CIDR) can be
// changed only while no address is assigned in it.
func (s *Service) UpdateSubnet(ctx context.Context, c access.Caller, id uuid.UUID, in SubnetInput) (*Subnet, error) {
	r, err := s.findManage(ctx, c, "network_subnets", id)
	if err != nil {
		return nil, err
	}
	v, err := in.check()
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var assigned int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM ip_assignments p WHERE p.subnet_id = $1 AND NOT (p.address <<= $2::cidr)`, id, v.prefix.String()).Scan(&assigned); err != nil {
			return err
		}
		if assigned > 0 {
			return apperr.Conflict("assignments_outside", fmt.Sprintf("%d assigned addresses are not in the new network. Change or delete them first.", assigned))
		}
		if _, err := tx.Exec(ctx, `UPDATE network_subnets SET cidr = $2, name = $3, vlan_id = $4, gateway = $5, dns_servers = $6, addressing = $7,
			dhcp_range_start = $8, dhcp_range_end = $9, dhcp_server_asset_id = $10, dhcp_server_note = $11, notes = $12 WHERE id = $1`,
			id, v.prefix.String(), in.Name, in.VLANID, v.gateway, addrsOrEmpty(v.dns), in.Addressing, v.start, v.end,
			in.DHCPServerAssetID, in.DHCPServerNote, in.Notes); err != nil {
			return err
		}
		d := subnetDetails(in, v)
		d["fields"] = []string{"cidr", "name", "vlan", "gateway", "dnsServers", "addressing", "dhcp", "notes"}
		return s.audit.Write(ctx, tx, networkEvent(c, "network_subnet.update", "network_subnet", r, id, d))
	})
	if err != nil {
		return nil, mapNetworkError(err, "subnet_exists", "This site already has that subnet.")
	}
	return s.getSubnet(ctx, c, id)
}

// DeleteSubnet removes a subnet and the addresses assigned in it.
func (s *Service) DeleteSubnet(ctx context.Context, c access.Caller, id uuid.UUID) error {
	r, err := s.findManage(ctx, c, "network_subnets", id)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var bits, assigned int
		if err := tx.QueryRow(ctx, `SELECT masklen(cidr), (SELECT count(*) FROM ip_assignments WHERE subnet_id = $1) FROM network_subnets WHERE id = $1`, id).Scan(&bits, &assigned); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM network_subnets WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, networkEvent(c, "network_subnet.delete", "network_subnet", r, id, map[string]any{"prefixLength": bits, "assignments": assigned}))
	})
}

// SubnetDevice is a managed device with an address in a subnet, read from
// its latest inventory.
type SubnetDevice struct {
	DeviceID   uuid.UUID `json:"deviceId"`
	Name       string    `json:"name"`
	SiteID     uuid.UUID `json:"siteId"`
	SiteName   string    `json:"siteName"`
	Interface  string    `json:"interface"`
	MAC        string    `json:"mac"`
	Addresses  []string  `json:"addresses"`
	Gateways   []string  `json:"gateways"`
	DNSServers []string  `json:"dnsServers"`
	ReportedAt time.Time `json:"reportedAt"`
}

// MaxSubnetDevices is the most devices a subnet's page lists.
const MaxSubnetDevices = 1000

// SubnetDevices lists the organization's devices whose reported interfaces
// have an address in the subnet, with their gateways and DNS servers.
// Nothing is stored: the addresses are the inventory's, as of its last
// report.
func (s *Service) SubnetDevices(ctx context.Context, c access.Caller, id uuid.UUID) ([]SubnetDevice, error) {
	n, err := s.getSubnet(ctx, c, id)
	if err != nil {
		return nil, err
	}
	prefix, err := netip.ParsePrefix(n.CIDR)
	if err != nil {
		return nil, err
	}
	out := []SubnetDevice{}
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT d.id, d.name, d.site_id, s.name, i.data->'interfaces', i.data->'gateways', i.data->'dnsServers', i.received_at
			FROM devices d JOIN sites s ON s.id = d.site_id JOIN device_inventory i ON i.device_id = d.id
			WHERE d.organization_id = $1 AND jsonb_typeof(i.data->'interfaces') = 'array' ORDER BY d.name, d.id`, n.OrganizationID)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var d SubnetDevice
			var ifaces []struct {
				Name      string   `json:"name"`
				MAC       string   `json:"mac"`
				Addresses []string `json:"addresses"`
			}
			if err := rows.Scan(&d.DeviceID, &d.Name, &d.SiteID, &d.SiteName, &ifaces, &d.Gateways, &d.DNSServers, &d.ReportedAt); err != nil {
				return err
			}
			for _, ifc := range ifaces {
				var mine []string
				for _, a := range ifc.Addresses {
					if p, err := netip.ParsePrefix(a); err == nil && prefix.Contains(p.Addr().Unmap()) {
						mine = append(mine, p.Addr().Unmap().String())
					}
				}
				if len(mine) == 0 {
					continue
				}
				x := d
				x.Interface, x.MAC, x.Addresses = ifc.Name, ifc.MAC, mine
				if x.Gateways == nil {
					x.Gateways = []string{}
				}
				if x.DNSServers == nil {
					x.DNSServers = []string{}
				}
				out = append(out, x)
				if len(out) >= MaxSubnetDevices {
					return nil
				}
			}
		}
		return rows.Err()
	})
	return out, err
}

// ---------------------------------------------------------------------------
// Address assignments
// ---------------------------------------------------------------------------

// Assignment is an address given to an asset or described.
type Assignment struct {
	ID             uuid.UUID  `json:"id"`
	OrganizationID uuid.UUID  `json:"organizationId"`
	SiteID         uuid.UUID  `json:"siteId"`
	SubnetID       uuid.UUID  `json:"subnetId"`
	SubnetCIDR     string     `json:"subnetCidr"`
	Address        string     `json:"address"`
	Kind           string     `json:"kind"`
	AssetID        *uuid.UUID `json:"assetId"`
	AssetName      string     `json:"assetName,omitempty"`
	Description    string     `json:"description"`
	Notes          string     `json:"notes"`
	CanManage      bool       `json:"canManage"`
}

// AssignmentInput makes or replaces an assignment. SubnetID is read only
// when making one.
type AssignmentInput struct {
	SubnetID    uuid.UUID  `json:"subnetId"`
	Address     string     `json:"address"`
	Kind        string     `json:"kind"`
	AssetID     *uuid.UUID `json:"assetId"`
	Description string     `json:"description"`
	Notes       string     `json:"notes"`
}

func (in *AssignmentInput) check() (netip.Addr, error) {
	in.Description, in.Notes = CleanLine(in.Description), cleanNote(in.Notes)
	f := apperr.Fields{}
	a, err := parseAddr("address", in.Address)
	if err != nil {
		f.Add("address", "Enter an IP address such as 192.168.1.20.")
	}
	f.Check(in.Kind == "static" || in.Kind == "reserved", "kind", "Choose static or reserved.")
	f.Check(in.AssetID != nil || in.Description != "", "description", "Name the asset or describe what has this address.")
	f.Check(!tooLong(in.Description, 200), "description", "This can be up to 200 characters.")
	f.Check(!tooLong(in.Notes, 2000), "notes", "Notes can be up to 2,000 characters.")
	return a, f.Err()
}

const assignmentSelect = `SELECT p.id, p.organization_id, p.site_id, p.subnet_id, n.cidr::text, host(p.address), p.kind, p.asset_id,
	coalesce(NULLIF(a.name, ''), a.kind, ''), p.description, p.notes
	FROM ip_assignments p JOIN network_subnets n ON n.id = p.subnet_id LEFT JOIN assets a ON a.id = p.asset_id`

func scanAssignment(row pgx.Row) (Assignment, error) {
	var p Assignment
	err := row.Scan(&p.ID, &p.OrganizationID, &p.SiteID, &p.SubnetID, &p.SubnetCIDR, &p.Address, &p.Kind, &p.AssetID, &p.AssetName, &p.Description, &p.Notes)
	return p, err
}

// ListAssignments lists an organization's assigned addresses, those of one
// site or those of one subnet, in address order.
func (s *Service) ListAssignments(ctx context.Context, c access.Caller, org uuid.UUID, site, subnet *uuid.UUID) ([]Assignment, error) {
	if err := s.listScope(ctx, c, org, site); err != nil {
		return nil, err
	}
	var out []Assignment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, assignmentSelect+` WHERE p.organization_id = $1 AND ($2::uuid IS NULL OR p.site_id = $2)
			AND ($3::uuid IS NULL OR p.subnet_id = $3) ORDER BY p.site_id, n.cidr, p.address LIMIT 10000`, org, site, subnet)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			p, err := scanAssignment(rows)
			if err != nil {
				return err
			}
			p.CanManage = canManageSite(c, p.OrganizationID, p.SiteID)
			out = append(out, p)
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) getAssignment(ctx context.Context, c access.Caller, id uuid.UUID) (*Assignment, error) {
	var p Assignment
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var err error
		p, err = scanAssignment(tx.QueryRow(ctx, assignmentSelect+` WHERE p.id = $1`, id))
		return err
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocView, rbac.Site(p.OrganizationID, p.SiteID)); err != nil {
		return nil, err
	}
	p.CanManage = canManageSite(c, p.OrganizationID, p.SiteID)
	return &p, nil
}

func assignmentDetails(in AssignmentInput) map[string]any {
	d := map[string]any{"kind": in.Kind}
	if in.AssetID != nil {
		d["assetId"] = in.AssetID.String()
	}
	return d
}

func mapAssignmentError(err error) error {
	if database.IsCheckViolation(err) && database.ConstraintName(err) == "ip_assignments_in_subnet" {
		return apperr.Invalid("address", "This address is not in the subnet.")
	}
	return mapNetworkError(err, "address_taken", "This address is already assigned in this subnet.")
}

// CreateAssignment assigns an address in a subnet.
func (s *Service) CreateAssignment(ctx context.Context, c access.Caller, in AssignmentInput) (*Assignment, error) {
	r, err := s.findManage(ctx, c, "network_subnets", in.SubnetID)
	if err != nil {
		return nil, err
	}
	addr, err := in.check()
	if err != nil {
		return nil, err
	}
	var id uuid.UUID
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(ctx, `SELECT count(*) FROM ip_assignments WHERE site_id = $1`, r.site).Scan(&n); err != nil {
			return err
		}
		if n >= MaxAssignments {
			return apperr.Conflict("too_many_addresses", "This site already has 5,000 assigned addresses, the most one site can have.")
		}
		if err := tx.QueryRow(ctx, `INSERT INTO ip_assignments (organization_id, site_id, subnet_id, address, kind, asset_id, description, notes)
			VALUES ($1, $2, $3, $4, $5, $6, $7, $8) RETURNING id`, r.org, r.site, in.SubnetID, addr, in.Kind, in.AssetID, in.Description, in.Notes).Scan(&id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, networkEvent(c, "ip_assignment.create", "ip_assignment", r, id, assignmentDetails(in)))
	})
	if err != nil {
		return nil, mapAssignmentError(err)
	}
	return s.getAssignment(ctx, c, id)
}

// UpdateAssignment replaces an assignment's address, kind, asset and text;
// it stays in its subnet.
func (s *Service) UpdateAssignment(ctx context.Context, c access.Caller, id uuid.UUID, in AssignmentInput) (*Assignment, error) {
	r, err := s.findManage(ctx, c, "ip_assignments", id)
	if err != nil {
		return nil, err
	}
	addr, err := in.check()
	if err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `UPDATE ip_assignments SET address = $2, kind = $3, asset_id = $4, description = $5, notes = $6 WHERE id = $1`,
			id, addr, in.Kind, in.AssetID, in.Description, in.Notes); err != nil {
			return err
		}
		d := assignmentDetails(in)
		d["fields"] = []string{"address", "kind", "asset", "description", "notes"}
		return s.audit.Write(ctx, tx, networkEvent(c, "ip_assignment.update", "ip_assignment", r, id, d))
	})
	if err != nil {
		return nil, mapAssignmentError(err)
	}
	return s.getAssignment(ctx, c, id)
}

// DeleteAssignment releases an assigned address.
func (s *Service) DeleteAssignment(ctx context.Context, c access.Caller, id uuid.UUID) error {
	r, err := s.findManage(ctx, c, "ip_assignments", id)
	if err != nil {
		return err
	}
	return s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `DELETE FROM ip_assignments WHERE id = $1`, id); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, networkEvent(c, "ip_assignment.delete", "ip_assignment", r, id, map[string]any{}))
	})
}

// ---------------------------------------------------------------------------
// Internet connections
// ---------------------------------------------------------------------------

// Connection holds the built-in fields of an asset of the kind
// internet_connection: the provider, the circuit and account, the
// bandwidth, the static addresses and when the contract ends.
type Connection struct {
	AssetID           uuid.UUID `json:"assetId"`
	Provider          string    `json:"provider"`
	CircuitID         string    `json:"circuitId"`
	AccountNumber     string    `json:"accountNumber"`
	BandwidthDownKbps *int64    `json:"bandwidthDownKbps"`
	BandwidthUpKbps   *int64    `json:"bandwidthUpKbps"`
	StaticAddresses   []string  `json:"staticAddresses"`
	// ContractEnd is a date, YYYY-MM-DD.
	ContractEnd *string `json:"contractEnd"`
	CanManage   bool    `json:"canManage"`
	// Asset is the asset's name and site, for lists.
	AssetName string    `json:"assetName"`
	SiteID    uuid.UUID `json:"siteId"`
	SiteName  string    `json:"siteName"`
}

// ConnectionInput replaces a connection's fields.
type ConnectionInput struct {
	Provider          string   `json:"provider"`
	CircuitID         string   `json:"circuitId"`
	AccountNumber     string   `json:"accountNumber"`
	BandwidthDownKbps *int64   `json:"bandwidthDownKbps"`
	BandwidthUpKbps   *int64   `json:"bandwidthUpKbps"`
	StaticAddresses   []string `json:"staticAddresses"`
	ContractEnd       *string  `json:"contractEnd"`
}

const connectionSelect = `SELECT a.id, coalesce(c.provider, ''), coalesce(c.circuit_id, ''), coalesce(c.account_number, ''),
	c.bandwidth_down_kbps, c.bandwidth_up_kbps, ARRAY(SELECT host(x) FROM unnest(coalesce(c.static_addresses, '{}')) x),
	to_char(c.contract_end, 'YYYY-MM-DD'), a.organization_id, coalesce(NULLIF(a.name, ''), 'Internet connection'), a.site_id, s.name
	FROM assets a JOIN sites s ON s.id = a.site_id LEFT JOIN asset_internet_connections c ON c.asset_id = a.id
	WHERE a.kind = 'internet_connection'`

func scanConnection(row pgx.Row) (Connection, uuid.UUID, error) {
	var x Connection
	var org uuid.UUID
	err := row.Scan(&x.AssetID, &x.Provider, &x.CircuitID, &x.AccountNumber, &x.BandwidthDownKbps, &x.BandwidthUpKbps, &x.StaticAddresses,
		&x.ContractEnd, &org, &x.AssetName, &x.SiteID, &x.SiteName)
	if x.StaticAddresses == nil {
		x.StaticAddresses = []string{}
	}
	return x, org, err
}

// ListConnections lists an organization's internet connection assets, or
// one site's, with their built-in fields.
func (s *Service) ListConnections(ctx context.Context, c access.Caller, org uuid.UUID, site *uuid.UUID) ([]Connection, error) {
	if err := s.listScope(ctx, c, org, site); err != nil {
		return nil, err
	}
	out := []Connection{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, connectionSelect+` AND a.organization_id = $1 AND ($2::uuid IS NULL OR a.site_id = $2) ORDER BY s.name, a.name, a.id LIMIT 1000`, org, site)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			x, o, err := scanConnection(rows)
			if err != nil {
				return err
			}
			x.CanManage = canManageSite(c, o, x.SiteID)
			out = append(out, x)
		}
		return rows.Err()
	})
	return out, err
}

// SetConnection replaces an internet connection asset's built-in fields.
func (s *Service) SetConnection(ctx context.Context, c access.Caller, asset uuid.UUID, in ConnectionInput) (*Connection, error) {
	var org, site uuid.UUID
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT organization_id, site_id FROM assets WHERE id = $1 AND kind = 'internet_connection'`, asset).Scan(&org, &site)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	if err != nil {
		return nil, err
	}
	if err := c.Require(rbac.PermDocManage, rbac.Site(org, site)); err != nil {
		return nil, err
	}
	in.Provider, in.CircuitID, in.AccountNumber = CleanLine(in.Provider), CleanLine(in.CircuitID), CleanLine(in.AccountNumber)
	f := apperr.Fields{}
	f.Check(!tooLong(in.Provider, MaxNameLength), "provider", "This can be up to 200 characters.")
	f.Check(!tooLong(in.CircuitID, MaxNameLength), "circuitId", "This can be up to 200 characters.")
	f.Check(!tooLong(in.AccountNumber, MaxNameLength), "accountNumber", "This can be up to 200 characters.")
	f.Check(in.BandwidthDownKbps == nil || *in.BandwidthDownKbps >= 0, "bandwidthDownKbps", "Give zero or more.")
	f.Check(in.BandwidthUpKbps == nil || *in.BandwidthUpKbps >= 0, "bandwidthUpKbps", "Give zero or more.")
	if len(in.StaticAddresses) > 32 {
		f.Add("staticAddresses", "List up to 32 addresses.")
	}
	var statics []netip.Addr
	for _, a := range in.StaticAddresses {
		p, err := parseAddr("staticAddresses", a)
		if err != nil {
			f.Add("staticAddresses", "Enter each static address as an IP address.")
			break
		}
		statics = append(statics, p)
	}
	var end *time.Time
	if in.ContractEnd != nil && strings.TrimSpace(*in.ContractEnd) != "" {
		t, err := time.Parse(time.DateOnly, strings.TrimSpace(*in.ContractEnd))
		if err != nil {
			f.Add("contractEnd", "Enter a date as YYYY-MM-DD.")
		}
		end = &t
	}
	if err := f.Err(); err != nil {
		return nil, err
	}
	err = s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if _, err := tx.Exec(ctx, `INSERT INTO asset_internet_connections (asset_id, organization_id, provider, circuit_id, account_number,
			bandwidth_down_kbps, bandwidth_up_kbps, static_addresses, contract_end) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)
			ON CONFLICT (asset_id) DO UPDATE SET provider = EXCLUDED.provider, circuit_id = EXCLUDED.circuit_id,
			account_number = EXCLUDED.account_number, bandwidth_down_kbps = EXCLUDED.bandwidth_down_kbps,
			bandwidth_up_kbps = EXCLUDED.bandwidth_up_kbps, static_addresses = EXCLUDED.static_addresses, contract_end = EXCLUDED.contract_end`,
			asset, org, in.Provider, in.CircuitID, in.AccountNumber, in.BandwidthDownKbps, in.BandwidthUpKbps, addrsOrEmpty(statics), end); err != nil {
			return err
		}
		fields := []string{"provider", "circuitId", "accountNumber", "bandwidth", "staticAddresses", "contractEnd"}
		return s.audit.Write(ctx, tx, networkEvent(c, "asset.connection_update", "asset", networkRow{org, site}, asset, map[string]any{"fields": fields}))
	})
	if err != nil {
		return nil, err
	}
	var out Connection
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		var o uuid.UUID
		var err error
		out, o, err = scanConnection(tx.QueryRow(ctx, connectionSelect+` AND a.id = $1`, asset))
		out.CanManage = canManageSite(c, o, out.SiteID)
		return err
	})
	return &out, err
}
