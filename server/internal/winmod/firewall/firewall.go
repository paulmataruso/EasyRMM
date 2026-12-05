// Package firewall is the catalog of the Windows Firewall management module
// (ADR-0089): reading the profiles and rules, creating, changing and deleting
// rules, and changing a profile, all through the NetSecurity cmdlets. The
// service in service.go adds per-organization policy templates and drift
// detection.
package firewall

import (
	"embed"
	"path"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

//go:embed scripts/*.ps1
var scripts embed.FS

func script(name string) string {
	b, err := scripts.ReadFile("scripts/" + name + ".ps1")
	if err != nil {
		panic("firewall: no script " + name)
	}
	return string(b)
}

// Profile names, directions and actions as Windows spells them.
var (
	ProfileNames = []string{"Domain", "Private", "Public"}
	Directions   = []string{"Inbound", "Outbound"}
	RuleActions  = []string{"Allow", "Block"}
)

// The forms a rule's text fields may take. A display name never holds a
// wildcard: the cmdlets read one as a pattern, and a delete must match only the
// rule that was named.
var (
	// NamePattern is a rule's display name.
	NamePattern = regexp.MustCompile(`^[^*?\[\]]+$`)
	// ProtocolPattern is Any, TCP, UDP, ICMPv4, ICMPv6 or a protocol number.
	ProtocolPattern = regexp.MustCompile(`^(Any|TCP|UDP|ICMPv4|ICMPv6|[0-9]{1,3})$`)
	// PortsPattern is Any or a comma-separated list of ports and port ranges.
	PortsPattern = regexp.MustCompile(`^(Any|[0-9]{1,5}(-[0-9]{1,5})?(,[0-9]{1,5}(-[0-9]{1,5})?)*)$`)
	// ProfilesPattern is Any or a comma-separated list of profile names.
	ProfilesPattern = regexp.MustCompile(`^(Any|(Domain|Private|Public)(,(Domain|Private|Public)){0,2})$`)
	// ProgramPattern is Any, System, a drive path or a path under an
	// environment variable.
	ProgramPattern = regexp.MustCompile(`^(Any|System|[A-Za-z]:\\[^<>|"*?]+|%[A-Za-z_]+%\\[^<>|"*?]+)$`)
	// AddressPattern is a comma-separated list of addresses, subnets, ranges and
	// the keywords (Any, LocalSubnet, DNS, DHCP, WINS, DefaultGateway, Internet,
	// Intranet, IntranetRemoteAccess, PlayToRenderers).
	AddressPattern = regexp.MustCompile(`^[A-Za-z0-9:./,\-]+$`)
)

// Profile is one firewall profile, as the computer applies it now.
type Profile struct {
	Name                  string `json:"name"`
	Enabled               bool   `json:"enabled"`
	DefaultInboundAction  string `json:"defaultInboundAction"`
	DefaultOutboundAction string `json:"defaultOutboundAction"`
	LogAllowed            bool   `json:"logAllowed"`
	LogBlocked            bool   `json:"logBlocked"`
	LogFileName           string `json:"logFileName"`
	LogMaxSizeKb          int    `json:"logMaxSizeKb"`
}

// RuleCounts are how many rules the computer has.
type RuleCounts struct {
	Total    int `json:"total"`
	Enabled  int `json:"enabled"`
	Inbound  int `json:"inbound"`
	Outbound int `json:"outbound"`
}

// Status is firewall.status's result.
type Status struct {
	Profiles []Profile  `json:"profiles"`
	Rules    RuleCounts `json:"rules"`
}

// Rule is one firewall rule. Name is the rule's identity on the computer;
// DisplayName is what a person sees and what the write actions address. Port,
// address and profile lists are comma-separated, "Any" when not restricted.
type Rule struct {
	Name          string `json:"name"`
	DisplayName   string `json:"displayName"`
	Description   string `json:"description"`
	Group         string `json:"group"`
	Direction     string `json:"direction"`
	Action        string `json:"action"`
	Enabled       bool   `json:"enabled"`
	Profile       string `json:"profile"`
	Protocol      string `json:"protocol"`
	LocalPort     string `json:"localPort"`
	RemotePort    string `json:"remotePort"`
	Program       string `json:"program"`
	RemoteAddress string `json:"remoteAddress"`
}

// Rules is firewall.rules' result: the rules that matched, as many as fit in
// a result (Truncated says some did not).
type Rules struct {
	Total     int    `json:"total"`
	Returned  int    `json:"returned"`
	Truncated bool   `json:"truncated"`
	Rules     []Rule `json:"rules"`
}

// RuleResult is firewall.rule_get's result.
type RuleResult struct {
	Rule Rule `json:"rule"`
}

// Changed is what a write returns: what was done and to which rule or profile.
type Changed struct {
	Summary string `json:"summary"`
	Name    string `json:"name"`
}

// drifterParams are the filters under which the drift check reads the rules:
// the enabled ones, which are the ones that act.
const drifterParams = `{"enabled":true}`

// DriftRulesParams is the parameter document of the firewall.rules read the
// drift check compares against.
func DriftRulesParams() []byte { return []byte(drifterParams) }

func text(name string, required bool, max int, pat *regexp.Regexp) winmod.Param {
	return winmod.Param{Name: name, Type: winmod.Text, Required: required, Min: 1, Max: max, Pattern: pat}
}

func ruleParams(create bool) []winmod.Param {
	ps := []winmod.Param{
		text("displayName", true, 256, NamePattern),
	}
	if !create {
		ps = append(ps, text("newDisplayName", false, 256, NamePattern))
	}
	return append(ps,
		winmod.Param{Name: "direction", Type: winmod.Enum, Required: create, Values: Directions},
		winmod.Param{Name: "action", Type: winmod.Enum, Required: create, Values: RuleActions},
		winmod.Param{Name: "enabled", Type: winmod.Bool},
		winmod.Param{Name: "description", Type: winmod.Text, Max: 512, AllowEmpty: true},
		text("profile", false, 32, ProfilesPattern),
		text("protocol", false, 8, ProtocolPattern),
		text("localPort", false, 256, PortsPattern),
		text("remotePort", false, 256, PortsPattern),
		text("program", false, 512, ProgramPattern),
		text("remoteAddress", false, 512, AddressPattern),
	)
}

// portsNeedProtocol refuses a port list without TCP or UDP, which the
// firewall would reject on the computer.
func portsNeedProtocol(params map[string]any, create bool) error {
	proto, _ := params["protocol"].(string)
	for _, f := range []string{"localPort", "remotePort"} {
		v, _ := params[f].(string)
		if v == "" || v == "Any" {
			continue
		}
		if proto != "TCP" && proto != "UDP" {
			if proto == "" && !create {
				continue // the rule's own protocol stands; the computer checks it
			}
			return apperr.Invalid("params."+f, "Ports need the TCP or UDP protocol.")
		}
	}
	return nil
}

// CodeWouldCutAgent is the refusal of a rule or a profile change that would stop the EasyRMM agent, the EasyPatch agent
// or MeshAgent from reaching the server. The computer's scripts use the same code.
const CodeWouldCutAgent = "would_cut_agent"

// CodeGuardRule is the refusal to change or remove a rule EasyRMM added to keep the agents connected while a profile
// blocks outbound traffic.
const CodeGuardRule = "agent_guard_rule"

// AgentGuardGroup is the group of the allow rules the product adds before it lets a profile block outbound traffic.
const AgentGuardGroup = "EasyRMM-AgentGuard"

var servers atomic.Pointer[[]agentreach.Endpoint]

// SetServerEndpoints tells the module where the agents connect (the console's address and MeshCentral's), so that it
// refuses a rule that blocks them. Call it while the server starts.
func SetServerEndpoints(eps []agentreach.Endpoint) { servers.Store(&eps) }

func serverEndpoints() []agentreach.Endpoint {
	if p := servers.Load(); p != nil {
		return *p
	}
	return nil
}

// agentPrograms are the programs that must reach the server, by file name.
var agentPrograms = []string{"easyrmm-agent.exe", "meshagent.exe", "easypatch.agent.exe"}

func isAgentProgram(p string) bool {
	base := strings.ToLower(path.Base(strings.ReplaceAll(p, `\`, "/")))
	return slices.Contains(agentPrograms, base)
}

// blocksAgent says why a new rule would stop the agents reaching the server, or "" when it would not. Only an enabled
// outbound Block rule can; Windows applies a Block rule before any Allow rule, so no allow rule makes up for it.
func blocksAgent(params map[string]any, eps []agentreach.Endpoint) string {
	str := func(k string) string { v, _ := params[k].(string); return strings.TrimSpace(v) }
	if str("direction") != "Outbound" || str("action") != "Block" {
		return ""
	}
	if en, ok := params["enabled"].(bool); ok && !en {
		return ""
	}
	prog := str("program")
	anyProgram := prog == "" || strings.EqualFold(prog, "any")
	if !anyProgram && !isAgentProgram(prog) {
		return ""
	}
	proto := strings.ToUpper(str("protocol"))
	if proto == "" {
		proto = "ANY"
	}
	ports := str("remotePort")
	if ports == "" {
		ports = "Any"
	}
	allPorts := strings.EqualFold(ports, "any")
	// Name lookups: the agents find the server by name, so a block of port 53 for every program stops them.
	if anyProgram && !allPorts && proto != "ICMPV4" && proto != "ICMPV6" && agentreach.PortListContains(ports, 53) && str("remoteAddress") == "" {
		return "it blocks outbound port 53, which the agents need to find the server by name"
	}
	if proto != "ANY" && proto != "TCP" {
		return ""
	}
	if !agentreach.AddressListContains(str("remoteAddress"), agentreach.Addresses(eps), true) {
		return ""
	}
	if allPorts {
		return "it blocks every outbound connection to the server's address"
	}
	for _, p := range agentreach.Ports(eps) {
		if agentreach.PortListContains(ports, p) {
			return "it blocks outbound port " + strconv.Itoa(p) + ", which the agents use to reach the server"
		}
	}
	return ""
}

func checkCreate(params map[string]any) error {
	if err := portsNeedProtocol(params, true); err != nil {
		return err
	}
	if why := blocksAgent(params, serverEndpoints()); why != "" {
		return apperr.Conflict(CodeWouldCutAgent, "That rule would cut this computer off from EasyRMM: "+why+". Nothing was changed. Name another program, or limit the rule to other addresses or ports.")
	}
	return nil
}

func checkUpdate(params map[string]any) error {
	changes := 0
	for k := range params {
		if k != "displayName" {
			changes++
		}
	}
	if changes == 0 {
		return apperr.Invalid("params", "Change at least one setting of the rule.")
	}
	return portsNeedProtocol(params, false)
}

func checkProfile(params map[string]any) error {
	if len(params) < 2 {
		return apperr.Invalid("params", "Change at least one setting of the profile.")
	}
	return nil
}

// Actions returns the firewall module's catalog entries.
func Actions() []winmod.Action {
	status := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.status", Label: "Read the firewall profiles", Version: 1,
		Script: script("status"), ScriptSHA256: pins["status"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[Status](),
	}
	status.Freshness = 5 * time.Minute
	status.Schedule = time.Hour

	rules := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.rules", Label: "List the firewall rules", Version: 1,
		Script: script("rules"), ScriptSHA256: pins["rules"],
		Permission: rbac.PermDeviceView, Timeout: 120,
		Keep: time.Hour, Decode: winmod.Typed[Rules](), CountField: "rules",
		Params: []winmod.Param{
			{Name: "direction", Type: winmod.Enum, Values: Directions},
			{Name: "action", Type: winmod.Enum, Values: RuleActions},
			{Name: "enabled", Type: winmod.Bool},
			text("profile", false, 8, regexp.MustCompile(`^(Domain|Private|Public)$`)),
			{Name: "program", Type: winmod.Text, Min: 1, Max: 260},
			{Name: "search", Type: winmod.Text, Min: 1, Max: 128},
			{Name: "limit", Type: winmod.Int, Min: 1, Max: 500},
		},
	}
	rules.Freshness = 5 * time.Minute

	get := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.rule_get", Label: "Read one firewall rule", Version: 1,
		Script: script("rule_get"), ScriptSHA256: pins["rule_get"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[RuleResult](),
		Params: []winmod.Param{text("displayName", true, 256, NamePattern)},
	}

	create := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.rule_create", Label: "Create a firewall rule", Version: 1,
		Script: script("rule_create"), ScriptSHA256: pins["rule_create"],
		Permission: rbac.PermDeviceConfigure, Timeout: 60, Changes: true, Confirm: true,
		Subject: "displayName", Check: checkCreate,
		Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[Changed](),
		Params: ruleParams(true),
	}

	update := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.rule_update", Label: "Change a firewall rule", Version: 1,
		Script: script("rule_update"), ScriptSHA256: pins["rule_update"],
		Permission: rbac.PermDeviceConfigure, Timeout: 60, Changes: true, Confirm: true,
		Subject: "displayName", Check: checkUpdate,
		Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[Changed](),
		Params: ruleParams(false),
	}

	del := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.rule_delete", Label: "Delete a firewall rule", Version: 1,
		Script: script("rule_delete"), ScriptSHA256: pins["rule_delete"],
		Permission: rbac.PermDeviceConfigure, Timeout: 60, Changes: true, Confirm: true,
		Subject: "displayName",
		Keep:    7 * 24 * time.Hour, Decode: winmod.Typed[Changed](),
		Params: []winmod.Param{text("displayName", true, 256, NamePattern)},
	}

	profile := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.profile_set", Label: "Change a firewall profile", Version: 1,
		Script: script("profile_set"), ScriptSHA256: pins["profile_set"],
		Permission: rbac.PermDeviceConfigure, Timeout: 60, Changes: true, Confirm: true,
		Subject: "profile", Check: checkProfile,
		Keep: 7 * 24 * time.Hour, Decode: winmod.Typed[Changed](),
		Params: []winmod.Param{
			{Name: "profile", Type: winmod.Enum, Required: true, Values: ProfileNames},
			{Name: "enabled", Type: winmod.Bool},
			{Name: "defaultInboundAction", Type: winmod.Enum, Values: RuleActions},
			{Name: "defaultOutboundAction", Type: winmod.Enum, Values: RuleActions},
			{Name: "logAllowed", Type: winmod.Bool},
			{Name: "logBlocked", Type: winmod.Bool},
		},
	}

	return []winmod.Action{status, rules, get, create, update, del, profile}
}
