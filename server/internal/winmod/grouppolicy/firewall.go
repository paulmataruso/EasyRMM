package grouppolicy

import (
	"regexp"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// Windows Defender Firewall with Advanced Security in a GPO (ADR-0083 section 4, slice 4). Microsoft documents a GPO session for it:
// Open-NetGPO loads the GPO, New-, Set- and Remove-NetFirewallRule and Set-NetFirewallProfile change the session, and Save-NetGPO saves it
// once. The GPO is named "<domain>\<name>". The backup-and-import route stays the fallback if the session route fails on a domain.

// FwRule is a firewall rule of a GPO.
type FwRule struct {
	Name          string `json:"name"`
	DisplayName   string `json:"displayName"`
	Description   string `json:"description"`
	Group         string `json:"group"`
	Enabled       bool   `json:"enabled"`
	Direction     string `json:"direction"`
	Action        string `json:"action"`
	Profile       string `json:"profile"`
	Protocol      string `json:"protocol"`
	LocalPort     string `json:"localPort"`
	RemotePort    string `json:"remotePort"`
	LocalAddress  string `json:"localAddress"`
	RemoteAddress string `json:"remoteAddress"`
	Program       string `json:"program"`
}

// FwProfile is one firewall profile's settings in a GPO.
type FwProfile struct {
	Name            string `json:"name"`
	Enabled         string `json:"enabled"`
	DefaultInbound  string `json:"defaultInbound"`
	DefaultOutbound string `json:"defaultOutbound"`
	LogAllowed      string `json:"logAllowed"`
	LogBlocked      string `json:"logBlocked"`
	LogFile         string `json:"logFile"`
	LogSizeKB       int    `json:"logSizeKb"`
}

// FwList is group_policy.fw_list's result.
type FwList struct {
	GPOID     string      `json:"gpoId"`
	Rules     []FwRule    `json:"rules"`
	Profiles  []FwProfile `json:"profiles"`
	Truncated bool        `json:"truncated"`
}

var (
	fwNameRe     = regexp.MustCompile(`^[\w{}.@() -]{1,200}$`)
	fwProfileRe  = regexp.MustCompile(`^(Any|(Domain|Private|Public)(,(Domain|Private|Public)){0,2})$`)
	fwProtocolRe = regexp.MustCompile(`^(Any|TCP|UDP|ICMPv4|ICMPv6|\d{1,3})$`)
	fwPortItem   = `(Any|RPC|RPCEPMap|Teredo|IPHTTPSIn|IPHTTPSOut|\d{1,5}(-\d{1,5})?)`
	fwPortsRe    = regexp.MustCompile(`^` + fwPortItem + `(,` + fwPortItem + `){0,19}$`)
	fwAddrItem   = `(Any|LocalSubnet|DNS|DHCP|WINS|DefaultGateway|Internet|Intranet|IntranetRemoteAccess|PlayToDevice|[0-9A-Fa-f:.]{2,45}(/\d{1,3})?(-[0-9A-Fa-f:.]{2,45})?)`
	fwAddrsRe    = regexp.MustCompile(`^` + fwAddrItem + `(,` + fwAddrItem + `){0,19}$`)
	fwProgramRe  = regexp.MustCompile(`^(Any|System|([A-Za-z]:|%[A-Za-z]+%)\\[^"<>|*?\r\n]{1,250})$`)
	fwLogFileRe  = regexp.MustCompile(`^([A-Za-z]:|%[A-Za-z]+%)\\[^"<>|*?\r\n]{1,250}$`)

	pFwName      = winmod.Param{Name: "ruleName", Type: winmod.Text, Min: 1, Max: 200, Pattern: fwNameRe}
	pFwDisplay   = winmod.Param{Name: "displayName", Type: winmod.Text, Min: 1, Max: 255}
	pFwDirection = winmod.Param{Name: "direction", Type: winmod.Enum, Values: []string{"Inbound", "Outbound"}}
	pFwAction    = winmod.Param{Name: "action", Type: winmod.Enum, Values: []string{"Allow", "Block"}}
	triState     = []string{"True", "False", "NotConfigured"}
)

func fwParams() []winmod.Param {
	return []winmod.Param{
		{Name: "description", Type: winmod.Text, Max: 500, AllowEmpty: true},
		pFwDirection, pFwAction,
		{Name: "enabled", Type: winmod.Bool},
		{Name: "profile", Type: winmod.Text, Max: 40, Pattern: fwProfileRe},
		{Name: "protocol", Type: winmod.Text, Max: 8, Pattern: fwProtocolRe},
		{Name: "localPort", Type: winmod.Text, Max: 200, Pattern: fwPortsRe},
		{Name: "remotePort", Type: winmod.Text, Max: 200, Pattern: fwPortsRe},
		{Name: "localAddress", Type: winmod.Text, Max: 600, Pattern: fwAddrsRe},
		{Name: "remoteAddress", Type: winmod.Text, Max: 600, Pattern: fwAddrsRe},
		{Name: "program", Type: winmod.Text, Max: 260, Pattern: fwProgramRe},
	}
}

func guardFwRule(p map[string]any) error {
	if err := guard("fw_rule_set")(p); err != nil {
		return err
	}
	_, existing := p["ruleName"]
	if !existing {
		for _, need := range []string{"displayName", "direction", "action"} {
			if _, ok := p[need]; !ok {
				return apperr.Invalid("params."+need, "A new rule needs a name, a direction and an action.")
			}
		}
	}
	proto, _ := p["protocol"].(string)
	for _, port := range []string{"localPort", "remotePort"} {
		if v, ok := p[port].(string); ok && v != "Any" && proto != "TCP" && proto != "UDP" {
			return apperr.Invalid("params."+port, "Ports go with the TCP or UDP protocol.")
		}
	}
	return nil
}

func guardFwProfile(p map[string]any) error {
	if err := guard("fw_profile_set")(p); err != nil {
		return err
	}
	for _, k := range []string{"enabled", "inbound", "outbound", "logAllowed", "logBlocked", "logFile", "logSizeKb"} {
		if _, ok := p[k]; ok {
			return nil
		}
	}
	return apperr.Invalid("params.enabled", "Change at least one setting of the profile.")
}

func firewallActions() []winmod.Action {
	list := read("fw_list", "List the firewall rules and profiles of a GPO", 300, pID)
	list.Decode, list.CountField, list.Freshness = winmod.Typed[FwList](), "rules", time.Minute

	set := write("fw_rule_set", "Add or change a firewall rule", 300, rbac.PermGPOManage, change(append([]winmod.Param{pID, pFwName, pFwDisplay}, fwParams()...)...))
	set.Check = guardFwRule

	remove := write("fw_rule_remove", "Remove a firewall rule", 300, rbac.PermGPOManage, change(pID, winmod.Param{Name: "ruleName", Type: winmod.Text, Required: true, Min: 1, Max: 200, Pattern: fwNameRe}))

	profile := write("fw_profile_set", "Change a firewall profile", 300, rbac.PermGPOManage, change(pID,
		winmod.Param{Name: "profileName", Type: winmod.Enum, Required: true, Values: []string{"Domain", "Private", "Public"}},
		winmod.Param{Name: "enabled", Type: winmod.Enum, Values: triState},
		winmod.Param{Name: "inbound", Type: winmod.Enum, Values: []string{"Allow", "Block", "NotConfigured"}},
		winmod.Param{Name: "outbound", Type: winmod.Enum, Values: []string{"Allow", "Block", "NotConfigured"}},
		winmod.Param{Name: "logAllowed", Type: winmod.Enum, Values: triState},
		winmod.Param{Name: "logBlocked", Type: winmod.Enum, Values: triState},
		winmod.Param{Name: "logFile", Type: winmod.Text, Max: 260, Pattern: fwLogFileRe},
		winmod.Param{Name: "logSizeKb", Type: winmod.Int, Min: 1, Max: 32767}))
	profile.Check = guardFwProfile
	return []winmod.Action{list, set, remove, profile}
}
