package grouppolicy

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Network policy in a GPO and delegation (ADR-0083 amendment 41). Each area uses the cmdlet that names the GPO, so nothing writes a file
// under SYSVOL: the Name Resolution Policy Table (DnsClient: "-GpoName"),
// connection security rules (NetSecurity: the GPO session of the firewall) and delegation (GroupPolicy: Set-GPPermission). They run through
// the gates of every change: step-up, typed reason, versions, an automatic backup, approval for a Default policy or a GPO linked at the
// domain root, to Domain Controllers or to a site, and an audit row with the text before and after.

// NrptRule is a rule of a GPO's Name Resolution Policy Table.
type NrptRule struct {
	Name             string `json:"name"`
	DisplayName      string `json:"displayName"`
	Comment          string `json:"comment"`
	Namespace        string `json:"namespace"`
	NameServers      string `json:"nameServers"`
	DNSSec           bool   `json:"dnssec"`
	DNSSecValidation bool   `json:"dnssecValidation"`
	DirectAccess     bool   `json:"directAccess"`
}

// NrptList is group_policy.nrpt_list's result.
type NrptList struct {
	GPOID     string     `json:"gpoId"`
	Rules     []NrptRule `json:"rules"`
	Truncated bool       `json:"truncated"`
}

// IpsecRule is a connection security rule of a GPO.
type IpsecRule struct {
	Name          string `json:"name"`
	DisplayName   string `json:"displayName"`
	Description   string `json:"description"`
	Enabled       bool   `json:"enabled"`
	Profile       string `json:"profile"`
	Mode          string `json:"mode"`
	Inbound       string `json:"inbound"`
	Outbound      string `json:"outbound"`
	Protocol      string `json:"protocol"`
	LocalPort     string `json:"localPort"`
	RemotePort    string `json:"remotePort"`
	LocalAddress  string `json:"localAddress"`
	RemoteAddress string `json:"remoteAddress"`
}

// IpsecList is group_policy.ipsec_list's result.
type IpsecList struct {
	GPOID     string      `json:"gpoId"`
	Rules     []IpsecRule `json:"rules"`
	Truncated bool        `json:"truncated"`
}

var (
	nrptRuleRe   = regexp.MustCompile(`^\{[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}\}$`)
	nrptSpace    = `(\.|\.?[A-Za-z0-9_-]{1,63}(\.[A-Za-z0-9_-]{1,63}){0,10}|[0-9A-Fa-f:.]{2,45}/\d{1,3})`
	nrptSpacesRe = regexp.MustCompile(`^` + nrptSpace + `(,` + nrptSpace + `)*$`)
	nrptServerRe = regexp.MustCompile(`^[0-9A-Fa-f:.]{2,45}(,[0-9A-Fa-f:.]{2,45}){0,9}$`)
	trusteeLevel = []string{"GpoRead", "GpoApply", "GpoEdit", "GpoEditDeleteModifySecurity"}
)

func guardNrpt(p map[string]any) error {
	if err := guard("nrpt_set")(p); err != nil {
		return err
	}
	if _, existing := p["ruleName"]; !existing {
		if _, ok := p["namespace"]; !ok {
			return apperr.Invalid("params.namespace", "A new rule needs a namespace.")
		}
	}
	for _, k := range []string{"namespace", "nameServers", "comment", "displayName", "dnssec", "dnssecValidation"} {
		if _, ok := p[k]; ok {
			return nil
		}
	}
	return apperr.Invalid("params.namespace", "Change at least one setting of the rule.")
}

func guardIpsec(p map[string]any) error {
	if err := guard("ipsec_set")(p); err != nil {
		return err
	}
	_, existing := p["ruleName"]
	if !existing {
		if _, ok := p["displayName"]; !ok {
			return apperr.Invalid("params.displayName", "A new rule needs a name.")
		}
	}
	proto, _ := p["protocol"].(string)
	for _, port := range []string{"localPort", "remotePort"} {
		if v, ok := p[port].(string); ok && v != "Any" && proto != "TCP" && proto != "UDP" {
			return apperr.Invalid("params."+port, "Ports go with the TCP or UDP protocol.")
		}
	}
	// A rule that requires authentication in both directions for every address cuts a computer off from everything that cannot
	// authenticate: it needs a scope, or the operator says so (decided in review).
	if in, out := str(p["inbound"]), str(p["outbound"]); in == "Require" || out == "Require" {
		scoped := func(k string) bool { v := str(p[k]); return v != "" && v != "Any" }
		if !scoped("remoteAddress") && !scoped("localAddress") && p["acknowledgeAllTraffic"] != true {
			return apperr.Invalid("params.remoteAddress", "Requiring authentication for all traffic can cut computers off. Name the addresses it covers, or confirm that it covers everything.")
		}
	}
	return nil
}

func str(v any) string { s, _ := v.(string); return s }

func netPolicyActions() []winmod.Action {
	nrptList := read("nrpt_list", "List the name resolution rules of a GPO", 300, pID)
	nrptList.Decode, nrptList.CountField, nrptList.Freshness = winmod.Typed[NrptList](), "rules", time.Minute
	nrptSet := write("nrpt_set", "Add or change a name resolution rule", 300, rbac.PermGPOManage, change(pID,
		winmod.Param{Name: "ruleName", Type: winmod.Text, Min: 38, Max: 38, Pattern: nrptRuleRe},
		winmod.Param{Name: "namespace", Type: winmod.Text, Min: 1, Max: 700, Pattern: nrptSpacesRe},
		winmod.Param{Name: "nameServers", Type: winmod.Text, Min: 2, Max: 480, Pattern: nrptServerRe},
		winmod.Param{Name: "comment", Type: winmod.Text, Max: 200, AllowEmpty: true},
		winmod.Param{Name: "displayName", Type: winmod.Text, Min: 1, Max: 128},
		winmod.Param{Name: "dnssec", Type: winmod.Bool},
		winmod.Param{Name: "dnssecValidation", Type: winmod.Bool}))
	nrptSet.Check = guardNrpt
	nrptRemove := write("nrpt_remove", "Remove a name resolution rule", 300, rbac.PermGPOManage, change(pID,
		winmod.Param{Name: "ruleName", Type: winmod.Text, Required: true, Min: 38, Max: 38, Pattern: nrptRuleRe}))

	ipsecList := read("ipsec_list", "List the connection security rules of a GPO", 300, pID)
	ipsecList.Decode, ipsecList.CountField, ipsecList.Freshness = winmod.Typed[IpsecList](), "rules", time.Minute
	ipsecSet := write("ipsec_set", "Add or change a connection security rule", 300, rbac.PermGPOManage, change(pID,
		pFwName, pFwDisplay,
		winmod.Param{Name: "description", Type: winmod.Text, Max: 500, AllowEmpty: true},
		winmod.Param{Name: "enabled", Type: winmod.Bool},
		winmod.Param{Name: "profile", Type: winmod.Text, Max: 40, Pattern: fwProfileRe},
		winmod.Param{Name: "mode", Type: winmod.Enum, Values: []string{"Transport"}},
		winmod.Param{Name: "inbound", Type: winmod.Enum, Values: []string{"None", "Request", "Require"}},
		winmod.Param{Name: "outbound", Type: winmod.Enum, Values: []string{"None", "Request", "Require"}},
		winmod.Param{Name: "protocol", Type: winmod.Text, Max: 8, Pattern: fwProtocolRe},
		winmod.Param{Name: "localPort", Type: winmod.Text, Max: 200, Pattern: fwPortsRe},
		winmod.Param{Name: "remotePort", Type: winmod.Text, Max: 200, Pattern: fwPortsRe},
		winmod.Param{Name: "localAddress", Type: winmod.Text, Max: 600, Pattern: fwAddrsRe},
		winmod.Param{Name: "remoteAddress", Type: winmod.Text, Max: 600, Pattern: fwAddrsRe},
		winmod.Param{Name: "auth", Type: winmod.Enum, Values: []string{"Default", "KerberosComputer"}},
		winmod.Param{Name: "acknowledgeAllTraffic", Type: winmod.Bool}))
	ipsecSet.Check = guardIpsec
	ipsecRemove := write("ipsec_remove", "Remove a connection security rule", 300, rbac.PermGPOManage, change(pID,
		winmod.Param{Name: "ruleName", Type: winmod.Text, Required: true, Min: 1, Max: 200, Pattern: fwNameRe}))

	permSet := write("perm_set", "Change a principal's permission on a GPO", 120, rbac.PermGPOManage, change(pID,
		winmod.Param{Name: "trustee", Type: winmod.SID, Required: true},
		winmod.Param{Name: "level", Type: winmod.Enum, Required: true, Values: trusteeLevel}))
	permRemove := destructive(write("perm_remove", "Remove a principal's permission on a GPO", 120, rbac.PermGPOManage, change(pID, pNameConfirm(),
		winmod.Param{Name: "trustee", Type: winmod.SID, Required: true})))

	return []winmod.Action{nrptList, nrptSet, nrptRemove, ipsecList, ipsecSet, ipsecRemove, permSet, permRemove}
}
