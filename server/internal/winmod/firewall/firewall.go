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
	// RuleStores are the places a rule can come from: Local is the computer's own store.
	RuleStores = []string{"Local", "GroupPolicy", "Dynamic", "Generated", "Hardcoded"}
	// EdgeTraversal are the settings of a rule's edge traversal.
	EdgeTraversal = []string{"Block", "Allow", "DeferToUser", "DeferToApp"}
)

// The forms a rule's text fields may take. A display name never holds a
// wildcard: the cmdlets read one as a pattern, and a delete must match only the
// rule that was named.
var (
	// NamePattern is a rule's display name.
	NamePattern = regexp.MustCompile(`^[^*?\[\]]+$`)
	// ProtocolPattern is Any, TCP, UDP, ICMPv4, ICMPv6 or a protocol number from 0 to 255 (GRE is 47, IGMP is 2).
	ProtocolPattern = regexp.MustCompile(`^(Any|TCP|UDP|ICMPv4|ICMPv6|[0-9]|[1-9][0-9]|1[0-9][0-9]|2[0-4][0-9]|25[0-5])$`)
	// PortsPattern is Any, a comma-separated list of ports and port ranges, or one of the keywords Windows knows for the
	// ports it picks itself: RPC and RPCEPMap (inbound TCP), IPHTTPSIn and IPHTTPSOut (TCP), Teredo and PlayToDiscovery
	// (inbound UDP). A keyword stands alone.
	PortsPattern = regexp.MustCompile(`^(Any|RPC|RPCEPMap|IPHTTPSIn|IPHTTPSOut|Teredo|PlayToDiscovery|[0-9]{1,5}(-[0-9]{1,5})?(,[0-9]{1,5}(-[0-9]{1,5})?)*)$`)
	// ProfilesPattern is Any or a comma-separated list of profile names.
	ProfilesPattern = regexp.MustCompile(`^(Any|(Domain|Private|Public)(,(Domain|Private|Public)){0,2})$`)
	// ProgramPattern is Any, System, a drive path or a path under an
	// environment variable.
	ProgramPattern = regexp.MustCompile(`^(Any|System|[A-Za-z]:\\[^<>|"*?]+|%[A-Za-z_]+%\\[^<>|"*?]+)$`)
	// AddressPattern is a comma-separated list of addresses, subnets, ranges and
	// the keywords (Any, LocalSubnet, DNS, DHCP, WINS, DefaultGateway, Internet,
	// Intranet, IntranetRemoteAccess, PlayToRenderers).
	AddressPattern = regexp.MustCompile(`^[A-Za-z0-9:./,\-]+$`)
	// RuleIDPattern is a rule's Name, the identity on the computer: no wildcard.
	RuleIDPattern = NamePattern
	// ServicePattern is Any or a service's short name.
	ServicePattern = regexp.MustCompile(`^(Any|[A-Za-z0-9_.$#@ \-]{1,256})$`)
	// InterfaceTypePattern is Any or a comma-separated list of Wired, Wireless and RemoteAccess.
	InterfaceTypePattern = regexp.MustCompile(`^(Any|(Wired|Wireless|RemoteAccess)(,(Wired|Wireless|RemoteAccess)){0,2})$`)
	// InterfaceAliasPattern is a comma-separated list of adapter names; a name holds no wildcard, quote or comma.
	InterfaceAliasPattern = regexp.MustCompile(`^[^,*?\[\]<>|"'` + "`" + `]+(,[^,*?\[\]<>|"'` + "`" + `]+)*$`)
	// IcmpTypePattern is Any or a comma-separated list of ICMP types, each a number or number:code.
	IcmpTypePattern = regexp.MustCompile(`^(Any|[0-9]{1,3}(:[0-9]{1,3})?(,[0-9]{1,3}(:[0-9]{1,3})?)*)$`)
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
	// LocalRulesIgnored says Group Policy turned local rules off on this profile: a rule made here does nothing there.
	LocalRulesIgnored bool `json:"localRulesIgnored,omitempty"`
}

// RuleCounts are how many rules the computer has.
type RuleCounts struct {
	Total    int `json:"total"`
	Enabled  int `json:"enabled"`
	Inbound  int `json:"inbound"`
	Outbound int `json:"outbound"`
	// Local and Policy are how many of the rules are the computer's own and how many Group Policy sets.
	Local  int `json:"local,omitempty"`
	Policy int `json:"policy,omitempty"`
}

// Status is firewall.status's result.
type Status struct {
	Profiles []Profile  `json:"profiles"`
	Rules    RuleCounts `json:"rules"`
}

// Rule is one firewall rule. Name is the rule's identity on the computer (the
// ruleId of the write actions; two rules can share a DisplayName, and a Group
// Policy copy can share a Name); DisplayName is what a person sees. Port,
// address and profile lists are comma-separated, "Any" when not restricted.
// The fields after RemoteAddress are left out when at their default: no
// service, any interface, any ICMP type, any local address, edge traversal Block.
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

	// Store is where the rule comes from: Local (the computer's own), GroupPolicy, or one of Windows' own stores
	// (Dynamic, Generated, Hardcoded). Gpo names the policy object when Store is GroupPolicy.
	Store string `json:"store,omitempty"`
	Gpo   string `json:"gpo,omitempty"`
	// Owner is easyrmm (a rule EasyRMM added), policy (set from outside the computer) or other. Editable says this
	// module may change the rule; Why says why not.
	Owner    string `json:"owner,omitempty"`
	Editable bool   `json:"editable"`
	// ViaChange says a change to the rule goes through the foreign actions, behind the three-minute revert (FW1b).
	ViaChange bool   `json:"viaChange,omitempty"`
	Why       string `json:"why,omitempty"`

	LocalAddress        string `json:"localAddress,omitempty"`
	Service             string `json:"service,omitempty"`
	InterfaceType       string `json:"interfaceType,omitempty"`
	InterfaceAlias      string `json:"interfaceAlias,omitempty"`
	IcmpType            string `json:"icmpType,omitempty"`
	EdgeTraversalPolicy string `json:"edgeTraversalPolicy,omitempty"`
}

// Rules is firewall.rules' result: one page of the rules that matched, sorted by display name and then Name, as many as
// fit in a result (Truncated says more follow: ask again with offset = Offset + Returned).
type Rules struct {
	Total     int    `json:"total"`
	Returned  int    `json:"returned"`
	Truncated bool   `json:"truncated"`
	Offset    int    `json:"offset,omitempty"`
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
	// RuleID is the rule's Name on the computer, for the next call. A profile change has none.
	RuleID string `json:"ruleId,omitempty"`
}

// ChoiceService is one Windows service, for a rule's service drop-down.
type ChoiceService struct {
	Name        string `json:"name"`
	DisplayName string `json:"displayName"`
	Path        string `json:"path"`
}

// ChoiceAdapter is one network adapter, for a rule's interface drop-down.
type ChoiceAdapter struct {
	Name        string `json:"name"`
	Description string `json:"description"`
	Status      string `json:"status"`
}

// Choices is firewall.choices' result: what the computer offers for the service and interface fields.
type Choices struct {
	Services []ChoiceService `json:"services"`
	Adapters []ChoiceAdapter `json:"adapters"`
	// RDPPorts and SSHPorts are the ports the computer really uses for Remote Desktop and OpenSSH Server. Empty
	// when it does not say (no sshd): the console then leaves the library's entry off and never offers 3389 or 22.
	RDPPorts  []string `json:"rdpPorts"`
	SSHPorts  []string `json:"sshPorts"`
	Truncated bool     `json:"truncated"`
}

// Program is one installed program, from the computer's Uninstall keys. Executable is the program file the icon names
// (empty when it names none); InstallLocation is the folder (empty when none).
type Program struct {
	Name            string `json:"name"`
	Publisher       string `json:"publisher"`
	Version         string `json:"version"`
	InstallLocation string `json:"installLocation"`
	Executable      string `json:"executable"`
}

// Programs is firewall.programs' result: one page of the installed programs, sorted by name.
type Programs struct {
	Total     int       `json:"total"`
	Returned  int       `json:"returned"`
	Truncated bool      `json:"truncated"`
	Offset    int       `json:"offset"`
	Programs  []Program `json:"programs"`
}

// ProgramFile is one program file under a folder.
type ProgramFile struct {
	Name string `json:"name"`
	Path string `json:"path"`
	Size int64  `json:"size"`
}

// ProgramFiles is firewall.program_files' result: the .exe files under a folder, three levels down at most, 200 at most.
type ProgramFiles struct {
	Folder    string        `json:"folder"`
	Truncated bool          `json:"truncated"`
	Files     []ProgramFile `json:"files"`
}

// BrowseEntry is a folder or a program file in firewall.browse's listing.
type BrowseEntry struct {
	Name string `json:"name"`
	Path string `json:"path"`
	Kind string `json:"kind"` // folder or file
	Size int64  `json:"size"`
}

// Browse is firewall.browse's result: the folders and program files of one folder on a local disk, or the local disks
// when no folder was named. Parent is empty at a disk's root.
type Browse struct {
	Path      string        `json:"path"`
	Parent    string        `json:"parent"`
	Truncated bool          `json:"truncated"`
	Entries   []BrowseEntry `json:"entries"`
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
		// ruleId, when given, picks the rule by its exact Name in the computer's own store, so rules that share a display
		// name can each be changed (and a Group Policy copy that shares the Name is never touched). displayName is then
		// the confirmation's subject only.
		ps = append(ps,
			text("ruleId", false, 256, RuleIDPattern),
			text("newDisplayName", false, 256, NamePattern),
			winmod.Param{Name: "allowSessionCut", Type: winmod.Bool},
		)
	}
	return append(ps, fieldParams(create)...)
}

// fieldParams are the settings of a rule; a create names direction and action, an update only what it changes.
func fieldParams(create bool) []winmod.Param {
	return []winmod.Param{
		{Name: "direction", Type: winmod.Enum, Required: create, Values: Directions},
		{Name: "action", Type: winmod.Enum, Required: create, Values: RuleActions},
		{Name: "enabled", Type: winmod.Bool},
		{Name: "description", Type: winmod.Text, Max: 512, AllowEmpty: true},
		text("profile", false, 32, ProfilesPattern),
		text("protocol", false, 8, ProtocolPattern),
		text("localPort", false, 256, PortsPattern),
		text("remotePort", false, 256, PortsPattern),
		text("program", false, 512, ProgramPattern),
		text("remoteAddress", false, 512, AddressPattern),
		text("localAddress", false, 512, AddressPattern),
		text("service", false, 256, ServicePattern),
		text("interfaceType", false, 64, InterfaceTypePattern),
		text("interfaceAlias", false, 512, InterfaceAliasPattern),
		text("icmpType", false, 128, IcmpTypePattern),
		{Name: "edgeTraversalPolicy", Type: winmod.Enum, Values: EdgeTraversal},
	}
}

// portKeywords are the port keywords Windows resolves itself: the rule field each belongs in, the protocol and the direction.
var portKeywords = map[string]struct{ field, proto, direction string }{
	"RPC":             {"localPort", "TCP", "Inbound"},
	"RPCEPMap":        {"localPort", "TCP", "Inbound"},
	"IPHTTPSIn":       {"localPort", "TCP", "Inbound"},
	"IPHTTPSOut":      {"remotePort", "TCP", "Outbound"},
	"Teredo":          {"localPort", "UDP", "Inbound"},
	"PlayToDiscovery": {"localPort", "UDP", "Inbound"},
}

// portsNeedProtocol refuses a port list without TCP or UDP, which the firewall would reject on the computer, and a port
// keyword in the wrong field, protocol or direction. On an update a protocol or direction the request does not name is
// the rule's own, which the computer checks.
func portsNeedProtocol(params map[string]any, create bool) error {
	proto, _ := params["protocol"].(string)
	direction, _ := params["direction"].(string)
	for _, f := range []string{"localPort", "remotePort"} {
		v, _ := params[f].(string)
		if v == "" || v == "Any" {
			continue
		}
		if proto != "TCP" && proto != "UDP" {
			if proto == "" && !create {
				continue
			}
			return apperr.Invalid("params."+f, "Ports need the TCP or UDP protocol.")
		}
		kw, ok := portKeywords[v]
		if !ok {
			continue
		}
		side := "local"
		if kw.field == "remotePort" {
			side = "remote"
		}
		switch {
		case f != kw.field:
			return apperr.Invalid("params."+f, v+" belongs in the "+side+" port.")
		case proto != kw.proto:
			return apperr.Invalid("params."+f, v+" needs the "+kw.proto+" protocol.")
		case direction != kw.direction && (direction != "" || create):
			return apperr.Invalid("params."+f, v+" is for "+strings.ToLower(kw.direction)+" rules.")
		}
	}
	return nil
}

// icmpAndEdge refuses an ICMP type on a rule that is not ICMPv4 or ICMPv6, and edge traversal on an outbound rule.
func icmpAndEdge(params map[string]any, create bool) error {
	proto, _ := params["protocol"].(string)
	if v, _ := params["icmpType"].(string); v != "" && v != "Any" {
		if proto != "ICMPv4" && proto != "ICMPv6" && (proto != "" || create) {
			return apperr.Invalid("params.icmpType", "An ICMP type needs the ICMPv4 or ICMPv6 protocol.")
		}
	}
	if v, _ := params["edgeTraversalPolicy"].(string); v != "" && v != "Block" {
		if d, _ := params["direction"].(string); d == "Outbound" {
			return apperr.Invalid("params.edgeTraversalPolicy", "Edge traversal is for inbound rules.")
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

// ServerEndpoints are the places the agents connect, as the server last set them.
func ServerEndpoints() []agentreach.Endpoint { return serverEndpoints() }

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
	if ports == "IPHTTPSOut" { // Windows' keyword for the outbound IP-HTTPS port, 443
		ports = "443"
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
	if err := icmpAndEdge(params, true); err != nil {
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
		if k != "displayName" && k != "ruleId" && k != "allowSessionCut" {
			changes++
		}
	}
	if changes == 0 {
		return apperr.Invalid("params", "Change at least one setting of the rule.")
	}
	if err := portsNeedProtocol(params, false); err != nil {
		return err
	}
	return icmpAndEdge(params, false)
}

// checkGet needs the rule named one way or the other.
func checkGet(params map[string]any) error {
	_, byName := params["displayName"]
	_, byID := params["ruleId"]
	if !byName && !byID {
		return apperr.Invalid("params", "Name the rule by its display name or its rule ID.")
	}
	if _, ok := params["store"]; ok && !byID {
		return apperr.Invalid("params.store", "The store goes with a rule ID.")
	}
	return nil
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
		Permission: rbac.PermDeviceView, Timeout: 180,
		Keep: time.Hour, Decode: winmod.Typed[Rules](), CountField: "rules",
		Params: []winmod.Param{
			{Name: "direction", Type: winmod.Enum, Values: Directions},
			{Name: "action", Type: winmod.Enum, Values: RuleActions},
			{Name: "enabled", Type: winmod.Bool},
			text("profile", false, 8, regexp.MustCompile(`^(Domain|Private|Public)$`)),
			{Name: "program", Type: winmod.Text, Min: 1, Max: 260},
			{Name: "search", Type: winmod.Text, Min: 1, Max: 128},
			{Name: "limit", Type: winmod.Int, Min: 1, Max: 500},
			{Name: "offset", Type: winmod.Int, Min: 0, Max: 100000},
		},
	}
	rules.Freshness = 5 * time.Minute

	get := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.rule_get", Label: "Read one firewall rule", Version: 1,
		Script: script("rule_get"), ScriptSHA256: pins["rule_get"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[RuleResult](), Check: checkGet,
		Params: []winmod.Param{
			text("displayName", false, 256, NamePattern),
			text("ruleId", false, 256, RuleIDPattern),
			{Name: "store", Type: winmod.Enum, Values: RuleStores},
		},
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
		Params: []winmod.Param{
			text("displayName", true, 256, NamePattern),
			text("ruleId", false, 256, RuleIDPattern),
			{Name: "allowSessionCut", Type: winmod.Bool},
		},
	}

	enable := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.rule_enable", Label: "Turn a firewall rule on or off", Version: 1,
		Script: script("rule_enable"), ScriptSHA256: pins["rule_enable"],
		Permission: rbac.PermDeviceConfigure, Timeout: 60, Changes: true, Confirm: true,
		Subject: "displayName",
		Keep:    7 * 24 * time.Hour, Decode: winmod.Typed[Changed](),
		Params: []winmod.Param{
			text("displayName", true, 256, NamePattern),
			text("ruleId", false, 256, RuleIDPattern),
			{Name: "enabled", Type: winmod.Bool, Required: true},
			{Name: "allowSessionCut", Type: winmod.Bool},
		},
	}

	choices := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.choices", Label: "List the services and network adapters", Version: 1,
		Script: script("choices"), ScriptSHA256: pins["choices"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[Choices](),
	}
	choices.Freshness = time.Hour

	programs := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.programs", Label: "List the installed programs", Version: 1,
		Script: script("programs"), ScriptSHA256: pins["programs"],
		Permission: rbac.PermDeviceView, Timeout: 120,
		Keep: time.Hour, Decode: winmod.Typed[Programs](), CountField: "programs",
		Params: []winmod.Param{
			{Name: "limit", Type: winmod.Int, Min: 1, Max: 500},
			{Name: "offset", Type: winmod.Int, Min: 0, Max: 100000},
		},
	}
	programs.Freshness = time.Hour

	programFiles := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.program_files", Label: "List the programs in a folder", Version: 1,
		Script: script("program_files"), ScriptSHA256: pins["program_files"],
		Permission: rbac.PermDeviceView, Timeout: 120,
		Keep: time.Hour, Decode: winmod.Typed[ProgramFiles](), CountField: "files",
		Params: []winmod.Param{{Name: "folder", Type: winmod.Path, Required: true}},
	}

	browse := winmod.Action{
		Module: modules.WindowsFirewall,
		Name:   "windows_firewall.browse", Label: "Browse the folders of this computer", Version: 1,
		Script: script("browse"), ScriptSHA256: pins["browse"],
		Permission: rbac.PermDeviceView, Timeout: 60,
		Keep: time.Hour, Decode: winmod.Typed[Browse](), CountField: "entries",
		Params: []winmod.Param{{Name: "path", Type: winmod.Path}},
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

	return append([]winmod.Action{status, rules, get, create, update, del, enable, choices, programs, programFiles, browse, profile}, foreignActions()...)
}
