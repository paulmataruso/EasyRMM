package activedirectory

import (
	"net/netip"
	"regexp"
	"strings"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Sites and services (ADR-0132): the sites, subnets and site links of a forest. All of it is in the Configuration
// partition, so every change reaches every domain of the forest and asks for a step-up.

// SiteServer is a domain controller's server object in a site.
type SiteServer struct {
	Name    string `json:"name"`
	DNSName string `json:"dnsName"`
	// Bridgehead says an administrator made it a preferred bridgehead; the ones the directory picks itself are not read.
	Bridgehead bool `json:"bridgehead"`
}

// ADSite is a site with the servers in it.
type ADSite struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Location    string `json:"location"`
	// TopologyGenerator is the server that builds the links into this site, empty when none is named.
	TopologyGenerator string       `json:"topologyGenerator"`
	Servers           []SiteServer `json:"servers"`
}

// ADSubnet is a subnet and the site it belongs to (empty when none).
type ADSubnet struct {
	Name        string `json:"name"`
	Site        string `json:"site"`
	Location    string `json:"location"`
	Description string `json:"description"`
}

// ADSiteLink is a link between sites. Cost and IntervalMinutes are nil where the link has none set.
type ADSiteLink struct {
	Name            string   `json:"name"`
	Transport       string   `json:"transport"`
	Sites           []string `json:"sites"`
	Cost            *int     `json:"cost"`
	IntervalMinutes *int     `json:"intervalMinutes"`
	// Scheduled says replication over the link is limited to certain hours.
	Scheduled bool `json:"scheduled"`
}

// Sites is active_directory.sites_read's result. Truncated says the forest has more than was returned.
type Sites struct {
	Sites     []ADSite     `json:"sites"`
	Subnets   []ADSubnet   `json:"subnets"`
	Links     []ADSiteLink `json:"links"`
	Truncated bool         `json:"truncated"`
}

// SiteChange is a change to sites, subnets or site links, with what it was and what it is now for the audit.
type SiteChange struct {
	Done   bool   `json:"done"`
	Before string `json:"before"`
	After  string `json:"after"`
}

var (
	// newSiteName is a name that works as a DNS label, which is what the directory asks of a site name.
	newSiteName = regexp.MustCompile(`^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$`)
	// subnetName is what an existing subnet may be called: an address and a prefix length.
	subnetName = regexp.MustCompile(`^[0-9A-Fa-f:.]{2,45}/[0-9]{1,3}$`)
)

// checkNewSubnet refuses a new subnet that is not a network address with its prefix length, written the usual way.
func checkNewSubnet(s string) string {
	p, err := netip.ParsePrefix(s)
	if err != nil || p.Addr().Is4In6() || p.Bits() == 0 {
		return "Use an address and a prefix length, such as 198.51.100.0/24 or 2001:db8::/48."
	}
	if p != p.Masked() {
		return "Use the network address: " + p.Masked().String() + "."
	}
	if p.String() != s {
		return "Write it as " + p.String() + "."
	}
	return ""
}

// checkSiteList refuses a list of a link's sites that is not at least two different site names, separated by commas.
func checkSiteList(s string) string {
	seen := map[string]bool{}
	for _, n := range strings.Split(s, ",") {
		key := strings.ToLower(n)
		if n != strings.TrimSpace(n) || n == "" || len(n) > 64 || seen[key] {
			return "List each site once, separated by commas."
		}
		seen[key] = true
	}
	if len(seen) < 2 {
		return "A site link joins at least two sites."
	}
	return ""
}

// checkSiteLinkChange refuses a change of nothing, and an interval the directory would round.
func checkSiteLinkChange(p map[string]any) error {
	_, cost := p["cost"]
	interval, every := p["intervalMinutes"].(int64)
	_, sites := p["sites"]
	if !cost && !every && !sites {
		return apperr.Invalid("params", "Change the cost, the interval or the sites.")
	}
	if every && interval%15 != 0 {
		return apperr.Invalid("params.intervalMinutes", "Use a multiple of 15 minutes.")
	}
	return nil
}

// siteWrite is a forest-wide change: a step-up and a typed confirmation, and what it was and is in the audit.
func siteWrite(name, label, subject string, params ...winmod.Param) winmod.Action {
	a := write(name, label, 120, rbac.PermADManage, withCredential(params...))
	a.Decode, a.Destructive, a.Subject = winmod.Typed[SiteChange](), true, subject
	a.AuditFromResult = []string{"before", "after"}
	return a
}

func siteParam(name string) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Name, Required: true, Max: 64}
}

// sitesActions are the actions of ADR-0132.
func sitesActions() []winmod.Action {
	list := read("sites_read", "Read sites, subnets and site links", 120, rbac.PermADView)
	list.Decode, list.CountField, list.Freshness = winmod.Typed[Sites](), "sites", 5*time.Minute

	newName := func(name string) winmod.Param {
		return winmod.Param{Name: name, Type: winmod.Name, Required: true, Pattern: newSiteName, Max: 63}
	}
	cidr := winmod.Param{Name: "cidr", Type: winmod.Text, Required: true, Pattern: subnetName, Max: 49}
	newCidr := cidr
	newCidr.Check = checkNewSubnet

	link := siteWrite("sitelink_set", "Change a site link", "link", siteParam("link"),
		winmod.Param{Name: "cost", Type: winmod.Int, Min: 1, Max: 99999},
		winmod.Param{Name: "intervalMinutes", Type: winmod.Int, Min: 15, Max: 10080},
		winmod.Param{Name: "sites", Type: winmod.Text, Max: 1024, Check: checkSiteList})
	link.Check = checkSiteLinkChange

	return []winmod.Action{
		list,
		siteWrite("site_create", "Create a site", "name", newName("name"), siteParam("link")),
		siteWrite("site_rename", "Rename a site", "name", siteParam("name"), newName("newName")),
		siteWrite("site_delete", "Delete a site", "name", siteParam("name")),
		siteWrite("subnet_create", "Create a subnet", "cidr", newCidr, siteParam("site"),
			winmod.Param{Name: "location", Type: winmod.Text, Max: 128}),
		siteWrite("subnet_set_site", "Move a subnet to another site", "cidr", cidr, siteParam("site")),
		siteWrite("subnet_delete", "Delete a subnet", "cidr", cidr),
		link,
	}
}
