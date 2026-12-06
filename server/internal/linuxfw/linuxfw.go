// Package linuxfw manages the firewall of Linux computers (ADR-0090): it
// detects the backend (nftables, iptables, ufw or firewalld), reads and
// changes its rules, keeps each organization's rule templates, and reports
// how far a computer is from its template.
//
// Every action is a job of the kind linux_firewall (package jobs), which
// runs EasyRMM's own script on the computer. The server keeps what the
// script reports: the last rules a device showed, and the last drift check.
package linuxfw

import (
	"bytes"
	"context"
	_ "embed" // the script
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"net/netip"
	"regexp"
	"slices"
	"strconv"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/linuxrevert"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/devices"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// ResultPrefix starts the last line of a job's output, the JSON result.
const ResultPrefix = "EASYRMM-LINUXFW-RESULT-V1 "

// maxResult bounds the result line.
const maxResult = 1 << 20

//go:embed linuxfw.sh
var script string

// The actions of a linux_firewall job.
const (
	ActionStatus        = "status"
	ActionRules         = "rules"
	ActionRuleAdd       = "rule_add"
	ActionRuleRemove    = "rule_remove"
	ActionRuleReplace   = "rule_replace"
	ActionTemplateApply = "template_apply"
	// The three actions that end or read a change (package changes sends them).
	ActionChangeKeep   = "change_keep"
	ActionChangeRevert = "change_revert"
	ActionChangeStatus = "change_status"
)

var actions = []string{ActionStatus, ActionRules, ActionRuleAdd, ActionRuleRemove, ActionRuleReplace, ActionTemplateApply,
	ActionChangeKeep, ActionChangeRevert, ActionChangeStatus}

// The modules of the changes this package opens (device_changes.module).
const (
	// ModuleRule is an edit of a rule EasyRMM did not add: it is kept by the server once the agent has run the
	// keep job, and goes back by itself otherwise.
	ModuleRule = "linux_firewall_rule"
	// ModulePrune is the removal of the rules a template no longer holds: a person keeps it.
	ModulePrune = "linux_firewall_prune"
	// ForeignWindow is the window of a foreign-rule edit, in seconds.
	ForeignWindow = 180
)

// The modes of template_apply: check changes nothing.
const (
	ModeCheck = "check"
	ModeApply = "apply"
	// ModePreview lists the rules EasyRMM added that the template no longer
	// holds (the extras of a drift check) and which of them must stay; it
	// changes nothing.
	ModePreview = "preview"
	// ModePrune removes the previewed rules that may go, after saving the
	// rules, and puts them back by itself after RevertSeconds unless ModeKeep
	// arrives first. It adds nothing.
	ModePrune = "prune"
	// ModeKeep cancels the revert of a prune and makes the rules permanent.
	ModeKeep = "keep"
	// RevertSeconds is how long a prune waits for ModeKeep.
	RevertSeconds = 90
)

// Backends are the firewalls EasyRMM manages.
var Backends = []string{"nftables", "iptables", "ufw", "firewalld"}

// Limits.
const (
	maxTemplateRules = 64
	maxRuleID        = 600
	maxStoredRules   = 2000
	maxTemplates     = 200
)

// Job time limits, in seconds: reads are quick; changes may wait on a lock.
const (
	readTimeout   = 120
	changeTimeout = 300
)

// Rule is a firewall rule in terms every backend shares. Port is a port or
// a range ("8000-8100"); Address is the remote address or range (the source
// of an inbound rule, the destination of an outbound one).
type Rule struct {
	Action    string `json:"action"`
	Direction string `json:"direction"`
	Protocol  string `json:"protocol"`
	Port      string `json:"port,omitempty"`
	Address   string `json:"address,omitempty"`
	// Zone is a firewalld zone; empty is the default zone.
	Zone    string `json:"zone,omitempty"`
	Comment string `json:"comment,omitempty"`
	// Family limits the rule to IPv4 or IPv6 ("ipv4", "ipv6"); empty is both.
	Family string `json:"family,omitempty"`
	// Interface is a network interface of the computer (nftables, iptables and ufw).
	Interface string `json:"interface,omitempty"`
	// Service is a firewalld service or a ufw application profile; the rule then has no protocol or port.
	Service string `json:"service,omitempty"`
	// ICMPType is the ICMP message the rule is for (protocols icmp and icmpv6); empty is every type.
	ICMPType string `json:"icmpType,omitempty"`
}

// Protocols a rule can be for.
var protocols = []string{"tcp", "udp", "any", "icmp", "icmpv6"}

// ICMPTypes are the ICMP messages the form offers, by the names nftables, iptables and firewalld share.
var ICMPTypes = []string{"echo-request", "echo-reply", "destination-unreachable", "time-exceeded", "parameter-problem"}

var (
	zoneRE    = regexp.MustCompile(`^[a-z][a-z0-9_-]{0,31}$`)
	commentRE = regexp.MustCompile(`^[A-Za-z0-9 ._:/-]{0,64}$`)
	// ifaceRE is an interface name as the kernel allows it (at most 15 characters).
	ifaceRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9_.:@-]{0,14}$`)
	// serviceRE is a firewalld service or a ufw profile name.
	serviceRE = regexp.MustCompile(`^[A-Za-z0-9][A-Za-z0-9 ._+-]{0,63}$`)
)

// Check validates the rule for a backend ("" for any) and puts it in its
// canonical form. field prefixes the names of invalid fields.
func (r *Rule) Check(f apperr.Fields, field, backend string) {
	name := func(n string) string {
		if field == "" {
			return n
		}
		return field + "." + n
	}
	if r.Direction == "" {
		r.Direction = "in"
	}
	f.Check(slices.Contains([]string{"allow", "deny", "reject", "limit"}, r.Action), name("action"), "Choose allow, deny, reject or limit.")
	f.Check(r.Action != "limit" || backend == "" || backend == "ufw", name("action"), "Limit (rate limiting) is a ufw action.")
	f.Check(slices.Contains([]string{"in", "out"}, r.Direction), name("direction"), "Choose in or out.")
	f.Check(slices.Contains(protocols, r.Protocol), name("protocol"), "Choose tcp, udp, any, icmp or icmpv6.")
	f.Check(backend != "firewalld" || r.Direction == "in", name("direction"), "firewalld rules here are for inbound traffic only.")
	f.Check(r.Action != "limit" || (r.Direction == "in" && (r.Protocol == "tcp" || r.Protocol == "udp")), name("action"),
		"Limit is for inbound tcp or udp rules.")
	f.Check(r.Family == "" || r.Family == "ipv4" || r.Family == "ipv6", name("family"), "Choose both, IPv4 or IPv6.")
	if r.Address != "" {
		a, ok := normalizeAddress(r.Address)
		f.Check(ok, name("address"), "Enter an IPv4 or IPv6 address or range such as 192.0.2.10 or 10.0.0.0/8.")
		r.Address = a
		if ok && r.Family != "" {
			f.Check((r.Family == "ipv6") == strings.Contains(a, ":"), name("family"), "The address and the IP version do not match.")
		}
	}
	f.Check(r.Interface == "" || ifaceRE.MatchString(r.Interface), name("interface"), "Choose one of the computer's network interfaces.")
	f.Check(r.Interface == "" || backend != "firewalld", name("interface"), "firewalld binds interfaces to zones; choose a zone instead.")
	f.Check(r.Service == "" || serviceRE.MatchString(r.Service), name("service"), "Choose a service from the list.")
	f.Check(r.Service == "" || backend == "" || backend == "ufw" || backend == "firewalld", name("service"),
		"Services are for firewalld, and application profiles for ufw.")
	f.Check(r.ICMPType == "" || slices.Contains(ICMPTypes, r.ICMPType), name("icmpType"), "Choose one of the listed ICMP types.")
	isICMP := r.Protocol == "icmp" || r.Protocol == "icmpv6"
	f.Check(r.ICMPType == "" || isICMP, name("icmpType"), "An ICMP type goes with the icmp or icmpv6 protocol.")
	f.Check(!isICMP || backend != "ufw", name("protocol"), "ufw rules here are for tcp, udp or any.")
	f.Check(!isICMP || backend != "firewalld" || r.ICMPType != "", name("protocol"), "A firewalld ICMP rule names the ICMP type.")
	f.Check(!isICMP || r.Action != "limit", name("action"), "Limit is for tcp or udp.")
	f.Check(r.Protocol != "icmp" || r.Family != "ipv6", name("family"), "icmp is for IPv4; use icmpv6 for IPv6.")
	f.Check(r.Protocol != "icmpv6" || r.Family != "ipv4", name("family"), "icmpv6 is for IPv6; use icmp for IPv4.")
	f.Check(!isICMP || r.Address == "" || (r.Protocol == "icmpv6") == strings.Contains(r.Address, ":"), name("address"),
		"The address does not match the ICMP version.")
	switch {
	case r.Service != "":
		f.Check(r.Protocol == "any" && r.Port == "" && r.ICMPType == "", name("service"), "A service takes no protocol, port or ICMP type.")
		f.Check(r.Direction == "in", name("direction"), "A service rule is for inbound traffic.")
		f.Check(r.Action != "limit", name("action"), "Limit is for ports.")
	case isICMP:
		f.Check(r.Port == "", name("port"), "An ICMP rule takes no port.")
	case r.Protocol == "any":
		f.Check(r.Port == "", name("port"), "A rule for any protocol takes no port.")
		f.Check(r.Address != "" || r.Interface != "", name("address"), "A rule for any protocol needs an address or an interface; without one it would allow or block everything.")
	case r.Protocol == "tcp" || r.Protocol == "udp":
		p, ok := normalizePort(r.Port)
		f.Check(ok, name("port"), "Enter a port from 1 to 65535, or a range such as 8000-8100.")
		r.Port = p
	}
	f.Check(r.Zone == "" || (backend == "" || backend == "firewalld") && zoneRE.MatchString(r.Zone), name("zone"),
		"A zone is a firewalld zone name.")
	f.Check(utf8.ValidString(r.Comment) && commentRE.MatchString(r.Comment), name("comment"),
		"A comment may hold letters, digits, spaces and . _ : / - only, at most 64 characters.")
}

// normalizePort checks a port or a range; a range of one is the port.
func normalizePort(s string) (string, bool) {
	s = strings.TrimSpace(s)
	port := func(s string) (int, bool) {
		n, err := strconv.Atoi(s)
		return n, err == nil && n >= 1 && n <= 65535 && strconv.Itoa(n) == s
	}
	lo, hi, isRange := strings.Cut(s, "-")
	a, ok := port(lo)
	if !ok {
		return s, false
	}
	if !isRange {
		return lo, true
	}
	b, ok := port(hi)
	if !ok || b < a {
		return s, false
	}
	if a == b {
		return lo, true
	}
	return lo + "-" + hi, true
}

// normalizeAddress checks an address or a range; a range is masked.
func normalizeAddress(s string) (string, bool) {
	s = strings.TrimSpace(s)
	if a, err := netip.ParseAddr(s); err == nil && a.Zone() == "" && !a.Is4In6() {
		return a.String(), true
	}
	p, err := netip.ParsePrefix(s)
	if err != nil || p.Addr().Zone() != "" || p.Addr().Is4In6() {
		return s, false
	}
	return p.Masked().String(), true
}

// word is the rule as the script takes it in a template: action, direction,
// protocol, port, address, zone and comment, divided by |.
func (r Rule) word() string {
	w := []string{r.Action, r.Direction, r.Protocol, r.Port, r.Address, r.Zone, r.Comment}
	if r.Family != "" || r.Interface != "" || r.Service != "" || r.ICMPType != "" {
		w = append(w, r.Family, r.Interface, r.Service, r.ICMPType)
	}
	return strings.Join(w, "|")
}

// ruleArgs are the script's words for one rule.
func (r Rule) args() []string {
	a := []string{"r-action=" + r.Action, "r-dir=" + r.Direction, "r-proto=" + r.Protocol, "r-port=" + r.Port,
		"r-addr=" + r.Address, "r-zone=" + r.Zone, "r-comment=" + r.Comment}
	if r.Family != "" {
		a = append(a, "r-family="+r.Family)
	}
	if r.Interface != "" {
		a = append(a, "r-iface="+r.Interface)
	}
	if r.Service != "" {
		a = append(a, "r-service="+r.Service)
	}
	if r.ICMPType != "" {
		a = append(a, "r-icmp="+r.ICMPType)
	}
	return a
}

// Params is what a linux_firewall job does.
type Params struct {
	Action string `json:"action"`
	// Rule is for rule_add and rule_replace (the new rule); RuleID for rule_remove and rule_replace (the old one).
	Rule   *Rule  `json:"rule,omitempty"`
	RuleID string `json:"ruleId,omitempty"`
	// OpID names the change a write opens, or the change a keep or revert is for. The console makes it when its
	// dialog opens; the server makes one when it is empty.
	OpID uuid.UUID `json:"opId,omitempty"`
	// Window is how long the host waits for the keep of the change this action opens (0: none is opened).
	Window int `json:"-"`
	// Foreign is set by the server for an edit of a rule EasyRMM did not add.
	Foreign bool `json:"-"`
	// TemplateID and Mode are for template_apply.
	TemplateID uuid.UUID `json:"templateId,omitempty"`
	Mode       string    `json:"mode,omitempty"`
	// Backend and Template are what template_apply compares with; they are
	// not stored with the job (the template is read again).
	Backend  string `json:"-"`
	Template []Rule `json:"-"`
	// Keys and RevertToken are for a prune: the previewed rules to remove, and the
	// name of this removal's revert.
	Keys        []string `json:"-"`
	RevertToken string   `json:"-"`
	// Servers are where the agents connect (host:port); the script keeps every rule it adds
	// from blocking them. The server fills them in; they are not stored with the job.
	Servers []string `json:"-"`
}

// payload is the part of Params a job keeps.
func (p Params) payload() json.RawMessage {
	b, _ := json.Marshal(struct {
		Action     string    `json:"action"`
		TemplateID uuid.UUID `json:"templateId"`
		Mode       string    `json:"mode"`
		OpID       uuid.UUID `json:"opId"`
	}{p.Action, p.TemplateID, p.Mode, p.OpID})
	return b
}

// Args are the script's arguments: the action, then its words.
func (p Params) Args(timeout int) []string {
	a := []string{p.Action}
	switch p.Action {
	case ActionRuleAdd:
		if p.Rule != nil {
			a = append(a, p.Rule.args()...)
		}
	case ActionRuleRemove:
		a = append(a, "id="+p.RuleID)
	case ActionRuleReplace:
		a = append(a, "id="+p.RuleID)
		if p.Rule != nil {
			a = append(a, p.Rule.args()...)
		}
	case ActionChangeKeep, ActionChangeRevert, ActionChangeStatus:
		a = append(a, "op="+p.OpID.String())
	case ActionTemplateApply:
		a = append(a, "mode="+p.Mode, "backend="+p.Backend)
		for _, r := range p.Template {
			a = append(a, "t-rule="+r.word())
		}
		if p.Mode == ModePrune {
			for _, k := range p.Keys {
				a = append(a, "x-key="+k)
			}
			a = append(a, "revert-token="+p.RevertToken, "revert-after="+strconv.Itoa(RevertSeconds))
		}
	}
	if p.Window > 0 {
		a = append(a, "op="+p.OpID.String(), "window="+strconv.Itoa(p.Window))
	}
	for _, s := range p.Servers {
		a = append(a, "srv="+s)
	}
	return append(a, "time-limit="+strconv.Itoa(timeout))
}

// Check validates the parameters.
func (p *Params) Check(f apperr.Fields) {
	f.Check(slices.Contains(actions, p.Action), "action", "Choose status, rules, rule_add, rule_remove, rule_replace or template_apply.")
	switch p.Action {
	case ActionRuleAdd:
		if p.Rule == nil {
			f.Add("rule", "Give the rule to add.")
			return
		}
		p.Rule.Check(f, "rule", "")
	case ActionRuleRemove:
		f.Check(validRuleID(p.RuleID), "ruleId", "Give the id of a rule from the list.")
	case ActionRuleReplace:
		f.Check(validRuleID(p.RuleID), "ruleId", "Give the id of a rule from the list.")
		if p.Rule == nil {
			f.Add("rule", "Give the rule that replaces it.")
			return
		}
		p.Rule.Check(f, "rule", "")
	case ActionChangeKeep, ActionChangeRevert, ActionChangeStatus:
		f.Check(p.OpID != uuid.Nil, "opId", "Give the change's operation ID.")
	case ActionTemplateApply:
		f.Check(slices.Contains([]string{ModeCheck, ModeApply, ModePreview, ModePrune, ModeKeep}, p.Mode), "mode", "Choose check, apply, preview, prune or keep.")
		if p.Mode == ModePrune {
			f.Check(len(p.Keys) > 0 && len(p.Keys) <= maxTemplateRules, "keys", "Choose the rules to remove from the preview.")
			for _, k := range p.Keys {
				f.Check(ruleKey.MatchString(k), "keys", "A rule to remove is named by its key from the preview.")
			}
			f.Check(revertToken.MatchString(p.RevertToken), "revertToken", "A removal needs a revert token.")
		}
		f.Check(len(p.Template) <= maxTemplateRules, "template", "A template has at most 64 rules.")
	}
}

// validRuleID reports whether id is a rule id as the script reports them:
// one line of printable text.
func validRuleID(id string) bool {
	if id == "" || len(id) > maxRuleID || !utf8.ValidString(id) {
		return false
	}
	for _, r := range id {
		if r < 0x20 || r == 0x7f {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------- results

// Chain is a chain or zone and its default policy.
type Chain struct {
	Name   string `json:"name"`
	Table  string `json:"table"`
	Policy string `json:"policy"`
}

// Rule owners: who put a rule there. EasyRMM's own rules carry its tag; "policy" is the policy wizard's.
const (
	OwnerEasyRMM = "easyrmm"
	OwnerPolicy  = "policy"
	OwnerOther   = "other"
)

// RuleEntry is a rule as the firewall holds it. ID names it for removal. Editable, Fields, Why and Owner are
// worked out by the server from Raw (see Describe), never by the script.
type RuleEntry struct {
	ID      string `json:"id"`
	Section string `json:"section"`
	Raw     string `json:"raw"`
	// Editable says whether the form can show and change the rule; Fields is the rule as the form shows it, and
	// Why says what the form cannot show when it is not editable.
	Editable bool   `json:"editable"`
	Fields   *Rule  `json:"fields,omitempty"`
	Why      string `json:"why,omitempty"`
	Owner    string `json:"owner,omitempty"`
}

// Zone is a firewalld zone.
type Zone struct {
	Name    string `json:"name"`
	Default bool   `json:"default"`
	Active  bool   `json:"active"`
}

// Interface is a network interface of the computer, for the form's drop-down.
type Interface struct {
	Name      string   `json:"name"`
	State     string   `json:"state"`
	Addresses []string `json:"addresses"`
}

// ChangeState is what the host says of the change a run opened, kept or reverted.
type ChangeState struct {
	OpID     string `json:"opId"`
	State    string `json:"state"`
	Deadline string `json:"deadline,omitempty"`
	Detail   string `json:"detail,omitempty"`
}

// DriftItem is whether one of a template's rules is on the computer.
type DriftItem struct {
	Index   int    `json:"index"`
	Present bool   `json:"present"`
	Error   string `json:"error,omitempty"`
}

// ExtraRule is a rule EasyRMM added that the template no longer holds: its key,
// the rule as the firewall prints it, and, when it must stay, why (loopback,
// established connections, SSH, a current SSH session).
type ExtraRule struct {
	Key  string `json:"key"`
	Raw  string `json:"raw"`
	Kept string `json:"kept"`
}

var (
	ruleKey     = regexp.MustCompile(`^[0-9a-f]{12}$`)
	revertToken = regexp.MustCompile(`^[0-9a-f-]{8,40}$`)
)

// TemplateResult is the comparison a template_apply run made. ExtraRules is
// set by a preview and a prune; RevertSeconds by a prune that removed something.
type TemplateResult struct {
	Mode          string      `json:"mode"`
	Items         []DriftItem `json:"items"`
	Extras        []string    `json:"extras"`
	ExtraRules    []ExtraRule `json:"extraRules"`
	RevertSeconds int         `json:"revertSeconds"`
}

// Result is what the script reports.
type Result struct {
	Action string `json:"action"`
	OK     bool   `json:"ok"`
	Error  string `json:"error"`
	// Code names a refusal of the agent guard (CodeWouldCutAgent, CodeRuleChanged, CodeNeededRule).
	Code       string          `json:"code,omitempty"`
	Message    string          `json:"message"`
	Backend    string          `json:"backend"`
	Layer      string          `json:"layer"`
	Active     bool            `json:"active"`
	Version    string          `json:"version"`
	Available  []string        `json:"available"`
	Persistent *bool           `json:"persistent"`
	Note       string          `json:"note"`
	Rules      *[]RuleEntry    `json:"rules"`
	Chains     []Chain         `json:"chains"`
	Profiles   []string        `json:"appProfiles"`
	Template   *TemplateResult `json:"template"`
	// Zones, Services and Interfaces are what the form's drop-downs offer: the computer's firewalld zones and
	// services, and its network interfaces. They come with the rules.
	Zones      []Zone      `json:"zones"`
	Services   []string    `json:"services"`
	Interfaces []Interface `json:"interfaces"`
	// SSHPorts are the ports sshd really listens on or is set to, found on the computer; empty when it has no sshd.
	SSHPorts []string `json:"sshPorts"`
	// Change is the host's record of the change this run opened, kept or reverted.
	Change *ChangeState `json:"change"`
}

var resultBackends = []string{"none", "nftables", "iptables", "ufw", "firewalld"}

// ParseResult reads the result from a job's output: the last line that
// starts with ResultPrefix. The error says what was wrong; it completes
// "the script finished, but ".
func ParseResult(stdout string) (*Result, error) {
	var line string
	for _, l := range strings.Split(stdout, "\n") {
		if strings.HasPrefix(l, ResultPrefix) {
			line = l
		}
	}
	if line == "" {
		return nil, errors.New("it did not report a result")
	}
	if len(line) > maxResult {
		return nil, errors.New("its result is too large")
	}
	dec := json.NewDecoder(strings.NewReader(strings.ToValidUTF8(strings.TrimPrefix(line, ResultPrefix), "?")))
	dec.DisallowUnknownFields()
	var r Result
	if err := dec.Decode(&r); err != nil {
		return nil, errors.New("its result could not be read")
	}
	switch {
	case !slices.Contains(actions, r.Action):
		return nil, errors.New("its result names an unknown action")
	case !slices.Contains(resultBackends, r.Backend):
		return nil, errors.New("its result names an unknown firewall")
	case r.Rules != nil && len(*r.Rules) > maxStoredRules, len(r.Chains) > maxStoredRules, len(r.Profiles) > 1000,
		len(r.Zones) > 200, len(r.Services) > 2000, len(r.Interfaces) > 500, len(r.SSHPorts) > 64:
		return nil, errors.New("its result lists too many rules")
	case r.Template != nil && (len(r.Template.Items) > maxTemplateRules || !slices.Contains([]string{ModeCheck, ModeApply, ModePreview, ModePrune}, r.Template.Mode)):
		return nil, errors.New("its template result is not valid")
	}
	for _, p := range r.SSHPorts {
		if n, err := strconv.Atoi(p); err != nil || n < 1 || n > 65535 {
			return nil, errors.New("its result names an sshd port that is not a port")
		}
	}
	if r.Rules != nil {
		for _, e := range *r.Rules {
			if e.ID == "" {
				return nil, errors.New("a rule has no id")
			}
		}
	}
	return &r, nil
}

// Drift is how a device compares with its assigned template.
type Drift struct {
	// Status is in_sync or drifted.
	Status    string      `json:"status"`
	Missing   int         `json:"missing"`
	Items     []DriftItem `json:"items"`
	Extras    []string    `json:"extras"`
	CheckedAt time.Time   `json:"checkedAt"`
	// ExtraRules is the last preview (or what a prune left), PreviewedAt when it was
	// made (empty once anything else ran), and RevertDeadline when a removal that
	// has not been kept puts its rules back.
	ExtraRules     []ExtraRule `json:"extraRules"`
	PreviewedAt    *time.Time  `json:"previewedAt"`
	RevertDeadline *time.Time  `json:"revertDeadline"`
}

// compare sums up a template comparison.
func compare(t *TemplateResult) (status string, missing int) {
	for _, it := range t.Items {
		if !it.Present {
			missing++
		}
	}
	if missing == 0 && len(t.Extras) == 0 {
		return "in_sync", 0
	}
	return "drifted", missing
}

// ---------------------------------------------------------------- service

// Service keeps the firewall state of Linux devices and starts their jobs.
type Service struct {
	db    *database.DB
	jobs  *jobs.Service
	audit *audit.Logger
	log   *slog.Logger
	// servers are where the agents connect: the console's address and MeshCentral's.
	servers []agentreach.Endpoint
	// changes keeps the open change of a computer (nil until RegisterChanges).
	changes *changes.Service
}

// RegisterChanges joins the device-change gate (package changes): every write of this kind is refused while the
// computer has an open change, and the edits that open one are kept or reverted through its jobs. Call it while
// the server starts.
func (s *Service) RegisterChanges(c *changes.Service) {
	s.changes = c
	c.RegisterWrites(jobs.KindLinuxFirewall, ActionRuleAdd, ActionRuleRemove, ActionRuleReplace, ActionTemplateApply)
	for _, name := range []string{ModuleRule, ModulePrune} {
		c.RegisterModule(changes.Module{
			Name: name, Perm: rbac.PermDeviceHarden,
			Keep: func(ch changes.Change) jobs.NativeJob {
				return s.changeJob(ch, ActionChangeKeep, "Firewall: keep the change")
			},
			Revert: func(ch changes.Change) jobs.NativeJob {
				return s.changeJob(ch, ActionChangeRevert, "Firewall: put the change back")
			},
			Status: func(ch changes.Change) jobs.NativeJob {
				return s.changeJob(ch, ActionChangeStatus, "Firewall: read the change")
			},
		})
	}
}

// changeJob is the job that keeps, reverts or reads one change on its computer.
func (s *Service) changeJob(ch changes.Change, action, label string) jobs.NativeJob {
	p := Params{Action: action, OpID: ch.ID}
	p.Servers = s.serverArgs()
	return jobs.NativeJob{
		Kind: jobs.KindLinuxFirewall, Name: label, Shell: agentproto.ShellBash, Body: scriptWithRevert(), Args: p.Args(readTimeout),
		Timeout: readTimeout, Payload: p.payload(), Perm: rbac.PermDeviceHarden, Verb: "change the firewall", Platform: "linux",
		AuditAction: "device.linux_firewall", Details: map[string]any{"action": action, "opId": ch.ID.String()},
	}
}

// scriptWithRevert is the firewall script run under the keep-or-revert library: the library's functions are
// there for every action, and RV_LIB names the text rv_arm copies into the revert runner.
func scriptWithRevert() string { return linuxrevert.Script(script) }

// SetServerEndpoints tells the module where the agents connect, so that no rule it adds
// blocks them. Call it while the server starts.
func (s *Service) SetServerEndpoints(eps []agentreach.Endpoint) { s.servers = eps }

// serverArgs are the endpoints as the script takes them.
func (s *Service) serverArgs() []string {
	out := make([]string, 0, len(s.servers))
	for _, e := range s.servers {
		out = append(out, e.String())
	}
	return out
}

// New returns a Service and registers it to read the results of
// linux_firewall jobs.
func New(db *database.DB, js *jobs.Service, auditLog *audit.Logger, log *slog.Logger) *Service {
	s := &Service{db: db, jobs: js, audit: auditLog, log: log}
	js.RegisterNative(jobs.KindLinuxFirewall, s.record)
	return s
}

// Template is an organization's rules for one backend.
type Template struct {
	ID             uuid.UUID `json:"id"`
	OrganizationID uuid.UUID `json:"organizationId"`
	Name           string    `json:"name"`
	Backend        string    `json:"backend"`
	Rules          []Rule    `json:"rules"`
	CreatedAt      time.Time `json:"createdAt"`
}

// TemplateInput creates a template.
type TemplateInput struct {
	OrganizationID uuid.UUID `json:"organizationId"`
	Name           string    `json:"name"`
	Backend        string    `json:"backend"`
	Rules          []Rule    `json:"rules"`
}

func (in *TemplateInput) check(f apperr.Fields) {
	in.Name = strings.TrimSpace(in.Name)
	f.Check(in.OrganizationID != uuid.Nil, "organizationId", "Choose an organization.")
	f.Check(in.Name != "" && utf8.RuneCountInString(in.Name) <= 80 && !strings.ContainsFunc(in.Name, func(r rune) bool { return r < 0x20 }),
		"name", "Enter a name of up to 80 characters.")
	f.Check(slices.Contains(Backends, in.Backend), "backend", "Choose nftables, iptables, ufw or firewalld.")
	f.Check(len(in.Rules) <= maxTemplateRules, "rules", "A template has at most 64 rules.")
	if in.Rules == nil {
		in.Rules = []Rule{}
	}
	for i := range in.Rules {
		if i >= maxTemplateRules {
			break
		}
		in.Rules[i].Check(f, fmt.Sprintf("rules.%d", i), in.Backend)
	}
}

// CreateTemplate keeps a template for an organization. It takes the
// permission to change firewalls in the organization.
func (s *Service) CreateTemplate(ctx context.Context, c access.Caller, in TemplateInput) (*Template, error) {
	f := apperr.Fields{}
	in.check(f)
	if err := f.Err(); err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermDeviceHarden, rbac.Org(in.OrganizationID)) {
		return nil, apperr.Forbidden()
	}
	if len(in.Rules) > 0 && len(s.servers) > 0 {
		addrs := agentreach.Addresses(s.servers)
		for _, r := range in.Rules {
			if err := GuardErr(r, s.servers, addrs); err != nil {
				return nil, err
			}
		}
	}
	t := &Template{OrganizationID: in.OrganizationID, Name: in.Name, Backend: in.Backend, Rules: in.Rules}
	rules, _ := json.Marshal(in.Rules)
	err := s.db.InTx(ctx, c.Scope, func(tx pgx.Tx) error {
		if err := tx.QueryRow(ctx, `INSERT INTO linux_firewall_templates (organization_id, name, backend, rules, created_by)
			VALUES ($1, $2, $3, $4, $5) RETURNING id, created_at`,
			in.OrganizationID, in.Name, in.Backend, rules, nullUUID(c.Actor.ID)).Scan(&t.ID, &t.CreatedAt); err != nil {
			return err
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: "linux_firewall.template.create", Outcome: audit.Success,
			OrganizationID: in.OrganizationID, TargetType: "linux_firewall_template", TargetID: t.ID.String(),
			Details: map[string]any{"name": in.Name, "backend": in.Backend, "rules": len(in.Rules)},
		})
	})
	var pg *pgconn.PgError
	switch {
	case errors.As(err, &pg) && pg.Code == "23505":
		return nil, apperr.Conflict("name_taken", "This organization already has a firewall template with that name.")
	case err != nil:
		return nil, err
	}
	return t, nil
}

// ListTemplates lists the templates the caller can see, of one organization
// when org is set, by name.
func (s *Service) ListTemplates(ctx context.Context, c access.Caller, org uuid.UUID) ([]*Template, error) {
	out := []*Template{}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		rows, err := tx.Query(ctx, `SELECT id, organization_id, name, backend, rules, created_at FROM linux_firewall_templates
			WHERE ($1::uuid IS NULL OR organization_id = $1) ORDER BY lower(name), id LIMIT $2`, nullUUID(org), maxTemplates)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var t Template
			if err := rows.Scan(&t.ID, &t.OrganizationID, &t.Name, &t.Backend, &t.Rules, &t.CreatedAt); err != nil {
				return err
			}
			if c.CanInOrg(rbac.PermDeviceView, t.OrganizationID) || c.CanAnywhere(rbac.PermDeviceView) {
				out = append(out, &t)
			}
		}
		return rows.Err()
	})
	return out, err
}

func (s *Service) template(ctx context.Context, c access.Caller, id uuid.UUID) (*Template, error) {
	var t Template
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		return tx.QueryRow(ctx, `SELECT id, organization_id, name, backend, rules, created_at FROM linux_firewall_templates WHERE id = $1`, id).
			Scan(&t.ID, &t.OrganizationID, &t.Name, &t.Backend, &t.Rules, &t.CreatedAt)
	})
	if errors.Is(err, pgx.ErrNoRows) {
		return nil, apperr.NotFound()
	}
	return &t, err
}

// device finds a Linux device the caller may view.
func (s *Service) device(ctx context.Context, c access.Caller, id uuid.UUID) (*devices.Device, error) {
	d, err := devices.Lookup(ctx, s.db, c, id)
	if err != nil {
		return nil, err
	}
	if d.Platform != "linux" {
		return nil, apperr.Invalid("deviceId", "The firewall module manages Linux computers; this is not one.")
	}
	return d, nil
}

// State is what the server knows of a device's firewall.
type State struct {
	DeviceID uuid.UUID `json:"deviceId"`
	// Known is false until a job has reported.
	Known      bool       `json:"known"`
	Backend    string     `json:"backend"`
	Layer      string     `json:"layer"`
	Active     bool       `json:"active"`
	Version    string     `json:"version"`
	Persistent *bool      `json:"persistent"`
	Available  []string   `json:"available"`
	CheckedAt  *time.Time `json:"checkedAt"`
	// Template is the template assigned to the device, and Drift how the
	// device compared with it at the last check.
	Template *Template `json:"template"`
	Drift    *Drift    `json:"drift"`
	// CanChange says whether the caller may change the firewall.
	CanChange bool `json:"canChange"`
}

// Rules is a device's rules as the last job listed them.
type Rules struct {
	DeviceID    uuid.UUID   `json:"deviceId"`
	Backend     string      `json:"backend"`
	Rules       []RuleEntry `json:"rules"`
	Chains      []Chain     `json:"chains"`
	AppProfiles []string    `json:"appProfiles"`
	ListedAt    *time.Time  `json:"listedAt"`
	// Zones, Services and Interfaces fill the rule form's drop-downs with what this computer really has.
	Zones      []Zone      `json:"zones"`
	Services   []string    `json:"services"`
	Interfaces []Interface `json:"interfaces"`
	// SSHPorts are the ports sshd really uses, as the computer reported them; the library's SSH entry follows them.
	SSHPorts []string `json:"sshPorts"`
}

// Status returns the last known state of a device's firewall.
func (s *Service) Status(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*State, error) {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	st := &State{DeviceID: deviceID, Backend: "unknown", Available: []string{},
		CanChange: c.Can(rbac.PermDeviceHarden, rbac.Site(d.OrganizationID, d.SiteID))}
	var tmpl *uuid.UUID
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT backend, layer, active, version, persistent, available, checked_at, template_id
			FROM linux_firewall_snapshots WHERE device_id = $1`, deviceID).
			Scan(&st.Backend, &st.Layer, &st.Active, &st.Version, &st.Persistent, &st.Available, &st.CheckedAt, &tmpl)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		if err != nil {
			return err
		}
		st.Known = st.CheckedAt != nil
		if tmpl == nil {
			return nil
		}
		t := &Template{}
		if err := tx.QueryRow(ctx, `SELECT id, organization_id, name, backend, rules, created_at FROM linux_firewall_templates WHERE id = $1`, *tmpl).
			Scan(&t.ID, &t.OrganizationID, &t.Name, &t.Backend, &t.Rules, &t.CreatedAt); err != nil {
			return err
		}
		st.Template = t
		dr := &Drift{}
		err = tx.QueryRow(ctx, `SELECT status, missing, items, extras, checked_at, extra_rules, previewed_at, revert_deadline FROM linux_firewall_drift
			WHERE device_id = $1 AND template_id = $2`, deviceID, *tmpl).
			Scan(&dr.Status, &dr.Missing, &dr.Items, &dr.Extras, &dr.CheckedAt, &dr.ExtraRules, &dr.PreviewedAt, &dr.RevertDeadline)
		if err == nil {
			st.Drift = dr
		} else if !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		return nil
	})
	return st, err
}

// ListRules returns the rules a device last listed.
func (s *Service) ListRules(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*Rules, error) {
	if _, err := s.device(ctx, c, deviceID); err != nil {
		return nil, err
	}
	out := &Rules{DeviceID: deviceID, Backend: "unknown", Rules: []RuleEntry{}, Chains: []Chain{}, AppProfiles: []string{},
		Zones: []Zone{}, Services: []string{}, Interfaces: []Interface{}, SSHPorts: []string{}}
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT backend, rules, chains, app_profiles, rules_at, zones, services, interfaces, ssh_ports
			FROM linux_firewall_snapshots WHERE device_id = $1`, deviceID).
			Scan(&out.Backend, &out.Rules, &out.Chains, &out.AppProfiles, &out.ListedAt, &out.Zones, &out.Services, &out.Interfaces, &out.SSHPorts)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	DescribeAll(out.Backend, out.Rules)
	return out, nil
}

// Start runs a firewall action on a device. Reading (status, rules, a drift
// check) needs the permission to run scripts there, as a hardening check
// does; changing needs device.harden.
//
// Every write is gated by the device-change gate (one open change per computer). An edit of a rule EasyRMM did not
// add (remove or replace) opens a change of its own: the host arms the revert before it changes anything, and the
// server keeps it once the agent has run the keep job, so a rule that cuts the agent off goes back by itself.
func (s *Service) Start(ctx context.Context, c access.Caller, deviceID uuid.UUID, p Params) (*jobs.Job, error) {
	f := apperr.Fields{}
	p.Check(f)
	if err := f.Err(); err != nil {
		return nil, err
	}
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	p.Servers = s.serverArgs()
	perm, verb, timeout := rbac.PermScriptRun, "check the firewall", readTimeout
	label := map[string]string{ActionStatus: "Firewall: detect", ActionRules: "Firewall: read rules"}[p.Action]
	var gate string
	var ref *jobs.ChangeRef
	switch p.Action {
	case ActionRuleAdd:
		if err := GuardErr(*p.Rule, s.servers, agentreach.Addresses(s.servers)); err != nil {
			return nil, err
		}
		perm, verb, timeout, label, gate = rbac.PermDeviceHarden, "change the firewall", changeTimeout, "Firewall: add rule", ActionRuleAdd
	case ActionRuleReplace:
		if err := GuardErr(*p.Rule, s.servers, agentreach.Addresses(s.servers)); err != nil {
			return nil, err
		}
		if e := s.listedRule(ctx, c, deviceID, p.RuleID); e != nil {
			if !e.Editable {
				return nil, apperr.Conflict("not_editable", "The form cannot change this rule: "+e.Why)
			}
			if e.Fields != nil && *e.Fields == *p.Rule {
				return nil, apperr.Invalid("rule", "Nothing was changed in the rule.")
			}
		}
		fallthrough
	case ActionRuleRemove:
		perm, verb, timeout = rbac.PermDeviceHarden, "change the firewall", changeTimeout
		label, gate = "Firewall: remove rule", p.Action
		if p.Action == ActionRuleReplace {
			label = "Firewall: change rule"
		}
		if s.changes != nil && s.ruleOwner(ctx, c, deviceID, p.RuleID) == OwnerOther {
			// A rule someone else made: the change is armed on the computer first and goes back at its deadline.
			p.Foreign, gate = true, ""
			if p.OpID == uuid.Nil {
				p.OpID = uuid.New()
			}
			p.Window = ForeignWindow
			spec, _ := json.Marshal(struct {
				Action string `json:"action"`
				RuleID string `json:"ruleId"`
				Rule   *Rule  `json:"rule,omitempty"`
			}{p.Action, p.RuleID, p.Rule})
			ref = &jobs.ChangeRef{OpID: p.OpID, Module: ModuleRule, RoundTrip: true, WindowSeconds: ForeignWindow, Spec: spec}
		}
	case ActionChangeKeep, ActionChangeRevert, ActionChangeStatus:
		return nil, apperr.Invalid("action", "Keep or revert a change through the device's changes.")
	case ActionTemplateApply:
		if p.Mode != ModeKeep {
			if err := s.fillTemplate(ctx, c, d.ID, &p); err != nil {
				return nil, err
			}
		}
		label, timeout = "Firewall: check template", readTimeout
		if p.Mode == ModePreview {
			label = "Firewall: preview the extra rules"
		}
		if p.Mode == ModeApply {
			perm, verb, timeout, label, gate = rbac.PermDeviceHarden, "change the firewall", changeTimeout, "Firewall: apply template", ActionTemplateApply
		}
		if p.Mode == ModePrune {
			perm, verb, timeout, label = rbac.PermDeviceHarden, "change the firewall", changeTimeout, "Firewall: remove extra rules"
			// The removal is a change a person keeps: armed on the computer before anything goes.
			id, perr := uuid.Parse(p.RevertToken)
			if perr != nil {
				return nil, apperr.Invalid("revertToken", "A removal needs a revert token.")
			}
			p.OpID, p.Window = id, RevertSeconds
			spec, _ := json.Marshal(struct {
				Action string   `json:"action"`
				Keys   []string `json:"keys"`
			}{p.Action, p.Keys})
			ref = &jobs.ChangeRef{OpID: id, Module: ModulePrune, WindowSeconds: RevertSeconds, Spec: spec}
		}
		if p.Mode == ModeKeep {
			return s.keepPrune(ctx, c, deviceID)
		}
	}
	details := map[string]any{"action": p.Action, "mode": p.Mode}
	if p.Rule != nil {
		details["rule"] = *p.Rule
	}
	if p.RuleID != "" {
		details["ruleId"] = p.RuleID
	}
	if p.TemplateID != uuid.Nil {
		details["templateId"] = p.TemplateID.String()
	}
	if p.Mode == ModePrune {
		details["keys"], details["revertSeconds"] = p.Keys, RevertSeconds
	}
	if p.Foreign {
		details["foreignRule"] = true
	}
	if p.OpID != uuid.Nil {
		details["opId"] = p.OpID.String()
	}
	return s.jobs.CreateNativeJob(ctx, c, deviceID, jobs.NativeJob{
		Kind: jobs.KindLinuxFirewall, Name: label, Shell: agentproto.ShellBash, Body: scriptWithRevert(), Args: p.Args(timeout),
		Timeout: timeout, Payload: p.payload(), Perm: perm, Verb: verb, Platform: "linux",
		AuditAction: "device.linux_firewall", Details: details, Action: gate, Change: ref,
	})
}

// Replace changes a rule that is there: the new rule takes the old one's place. It needs the computer's name typed
// (confirm) and device.harden; the API asks for a step-up first. A rule EasyRMM did not add is changed under a
// change that goes back by itself unless the agent is still there (see Start).
func (s *Service) Replace(ctx context.Context, c access.Caller, deviceID uuid.UUID, ruleID, confirm string, opID uuid.UUID, rule Rule) (*jobs.Job, error) {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !strings.EqualFold(strings.TrimSpace(confirm), strings.TrimSpace(d.Name)) {
		return nil, apperr.Invalid("confirm", "Type the computer's name to confirm.")
	}
	return s.Start(ctx, c, deviceID, Params{Action: ActionRuleReplace, RuleID: ruleID, Rule: &rule, OpID: opID})
}

// Remove takes a rule away. It needs the computer's name typed (confirm) and device.harden; the API asks for a
// step-up first. A rule EasyRMM did not add is removed under a change that goes back by itself unless the agent is
// still there (see Start).
func (s *Service) Remove(ctx context.Context, c access.Caller, deviceID uuid.UUID, ruleID, confirm string, opID uuid.UUID) (*jobs.Job, error) {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !strings.EqualFold(strings.TrimSpace(confirm), strings.TrimSpace(d.Name)) {
		return nil, apperr.Invalid("confirm", "Type the computer's name to confirm.")
	}
	return s.Start(ctx, c, deviceID, Params{Action: ActionRuleRemove, RuleID: ruleID, OpID: opID})
}

// keepPrune keeps the open removal of a computer: the job goes through the device's changes, so the change is
// recorded as kept by this person.
func (s *Service) keepPrune(ctx context.Context, c access.Caller, deviceID uuid.UUID) (*jobs.Job, error) {
	if s.changes == nil {
		return nil, apperr.NotFound()
	}
	list, err := s.changes.List(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	for _, ch := range list {
		if ch.Module == ModulePrune && ch.Open {
			_, job, err := s.changes.Keep(ctx, c, deviceID, ch.ID)
			if err != nil {
				return nil, err
			}
			if job != nil {
				return job, nil
			}
		}
	}
	return nil, apperr.Conflict("nothing_to_keep", "There is no removal waiting to be kept on this computer.")
}

// listedRule is the rule the last list showed under id, or nil when it shows none.
func (s *Service) listedRule(ctx context.Context, c access.Caller, deviceID uuid.UUID, id string) *RuleEntry {
	rules, err := s.ListRules(ctx, c, deviceID)
	if err != nil {
		return nil
	}
	for i := range rules.Rules {
		if rules.Rules[i].ID == id {
			return &rules.Rules[i]
		}
	}
	return nil
}

// ruleOwner says who made the rule the list showed under id: "easyrmm", "policy" or "other". A rule the last list
// does not show is "other": an edit of something unknown is the careful case.
func (s *Service) ruleOwner(ctx context.Context, c access.Caller, deviceID uuid.UUID, id string) string {
	if e := s.listedRule(ctx, c, deviceID, id); e != nil && e.Owner != "" {
		return e.Owner
	}
	return OwnerOther
}

// Prune removes the rules a preview listed, and only those that may go. It needs
// the computer's name typed (confirm), a preview of the last hour that lists
// every key sent as a rule that may be removed, and device.harden; the API asks
// for a step-up first. The rules come back by themselves after RevertSeconds
// unless Keep follows.
func (s *Service) Prune(ctx context.Context, c access.Caller, deviceID uuid.UUID, confirm string, keys []string) (*jobs.Job, error) {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !strings.EqualFold(strings.TrimSpace(confirm), strings.TrimSpace(d.Name)) {
		return nil, apperr.Invalid("confirm", "Type the computer's name to confirm.")
	}
	var previewed *time.Time
	var listed []ExtraRule
	err = s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT previewed_at, extra_rules FROM linux_firewall_drift WHERE device_id = $1`, deviceID).Scan(&previewed, &listed)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return nil, err
	}
	if previewed == nil || time.Since(*previewed) > time.Hour {
		return nil, apperr.Conflict("preview_required", "Preview the rules first: nothing is removed that was not shown.")
	}
	removable := map[string]bool{}
	for _, e := range listed {
		if e.Kept == "" {
			removable[e.Key] = true
		}
	}
	for _, k := range keys {
		if !removable[k] {
			return nil, apperr.Invalid("keys", "A rule is not in the preview, or must stay.")
		}
	}
	return s.Start(ctx, c, deviceID, Params{Action: ActionTemplateApply, Mode: ModePrune, Keys: keys, RevertToken: uuid.NewString()})
}

// fillTemplate reads the device's assigned template into p.
func (s *Service) fillTemplate(ctx context.Context, c access.Caller, device uuid.UUID, p *Params) error {
	var id *uuid.UUID
	err := s.db.ReadTx(ctx, c.Scope, func(tx pgx.Tx) error {
		err := tx.QueryRow(ctx, `SELECT template_id FROM linux_firewall_snapshots WHERE device_id = $1`, device).Scan(&id)
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return err
	})
	if err != nil {
		return err
	}
	if id == nil {
		return apperr.Invalid("templateId", "No firewall template is assigned to this device.")
	}
	t, err := s.template(ctx, c, *id)
	if err != nil {
		return err
	}
	p.TemplateID, p.Backend, p.Template = t.ID, t.Backend, t.Rules
	return nil
}

// AssignTemplate assigns a template to a device, or removes the assignment
// when template is nil. The template must be the device's organization's
// and, once the device's firewall is known, for its backend.
func (s *Service) AssignTemplate(ctx context.Context, c access.Caller, deviceID uuid.UUID, template *uuid.UUID) (*State, error) {
	d, err := s.device(ctx, c, deviceID)
	if err != nil {
		return nil, err
	}
	if !c.Can(rbac.PermDeviceHarden, rbac.Site(d.OrganizationID, d.SiteID)) {
		return nil, apperr.Forbidden()
	}
	var t *Template
	if template != nil {
		if t, err = s.template(ctx, c, *template); err != nil {
			if errors.Is(err, apperr.ErrNotFound) {
				return nil, apperr.Invalid("templateId", "That template does not exist.")
			}
			return nil, err
		}
		if t.OrganizationID != d.OrganizationID {
			return nil, apperr.Invalid("templateId", "That template belongs to another organization.")
		}
	}
	err = s.db.InTx(ctx, database.System, func(tx pgx.Tx) error {
		var backend string
		err := tx.QueryRow(ctx, `SELECT backend FROM linux_firewall_snapshots WHERE device_id = $1`, deviceID).Scan(&backend)
		if err != nil && !errors.Is(err, pgx.ErrNoRows) {
			return err
		}
		if t != nil && slices.Contains(Backends, backend) && backend != t.Backend {
			return apperr.Invalid("templateId", "That template is for "+t.Backend+"; this computer uses "+backend+".")
		}
		if _, err := tx.Exec(ctx, `INSERT INTO linux_firewall_snapshots (device_id, template_id) VALUES ($1, $2)
			ON CONFLICT (device_id) DO UPDATE SET template_id = EXCLUDED.template_id`, deviceID, template); err != nil {
			return err
		}
		if _, err := tx.Exec(ctx, `DELETE FROM linux_firewall_drift WHERE device_id = $1`, deviceID); err != nil {
			return err
		}
		details := map[string]any{"device": d.Name}
		if t != nil {
			details["template"] = t.Name
		}
		return s.audit.Write(ctx, tx, audit.Event{
			Actor: c.Actor, Action: "device.linux_firewall.template", Outcome: audit.Success,
			OrganizationID: d.OrganizationID, SiteID: d.SiteID, DeviceID: d.ID,
			TargetType: "device", TargetID: d.ID.String(), Details: details,
		})
	})
	if err != nil {
		return nil, err
	}
	return s.Status(ctx, c, deviceID)
}

// payload is what record reads back from a job.
type jobPayload struct {
	Action     string    `json:"action"`
	TemplateID uuid.UUID `json:"templateId"`
	Mode       string    `json:"mode"`
	// OpID is the change the job opened, kept, reverted or read (nil for the rest).
	OpID uuid.UUID `json:"opId"`
}

// settle puts the host's record of a change into the device's change row.
func (s *Service) settle(ctx context.Context, tx pgx.Tx, op uuid.UUID, state string, deadline string, detail any) error {
	if s.changes == nil || op == uuid.Nil {
		return nil
	}
	rec := changes.HostRecord{State: state}
	if t, err := time.Parse(time.RFC3339, deadline); err == nil {
		rec.Deadline = &t
	}
	rec.Detail, _ = json.Marshal(detail)
	return s.changes.Settle(ctx, tx, op, rec)
}

// record keeps what a successful run reported: the device's firewall, its
// rules when the run listed them, and the template comparison when it made
// one. A run that started before the one whose result is kept changes
// nothing.
func (s *Service) record(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	res, err := ParseResult(r.Stdout)
	if err != nil {
		return jobs.RefusedResult(strings.TrimPrefix(err.Error(), "the "))
	}
	var p jobPayload
	if err := json.Unmarshal(r.Payload, &p); err != nil || res.Action != p.Action {
		return jobs.RefusedResult("its result is for another action")
	}
	if res.Code != "" {
		if p.OpID != uuid.Nil && s.changes != nil {
			// The change was opened with the job and the computer refused it: close it, with the reason, so the
			// computer is not held shut until a deadline that was never armed.
			return s.settle(ctx, tx, p.OpID, changes.HostRefused, "", map[string]string{"code": res.Code, "message": res.Error})
		}
		// The guard refused the change on the computer; the run fails with the reason.
		return jobs.RefusedResult("refused the change (" + res.Code + "): " + res.Error)
	}
	if p.OpID != uuid.Nil && res.Change == nil {
		return jobs.RefusedResult("did not report the change it was for")
	}
	var rules, chains, profiles []byte
	zones, _ := json.Marshal(nonNil(res.Zones))
	services, _ := json.Marshal(nonNil(res.Services))
	ifaces, _ := json.Marshal(nonNil(res.Interfaces))
	sshPorts, _ := json.Marshal(nonNil(res.SSHPorts))
	if res.Rules != nil {
		rules, _ = json.Marshal(res.Rules)
		chains, _ = json.Marshal(nonNil(res.Chains))
		profiles, _ = json.Marshal(nonNil(res.Profiles))
	}
	avail, _ := json.Marshal(nonNil(res.Available))
	// The firewall's own refusals (no firewall, inactive) are results too:
	// they are what the device has.
	if _, err := tx.Exec(ctx, `INSERT INTO linux_firewall_snapshots (device_id, backend, layer, active, version, persistent, available,
			rules, chains, app_profiles, rules_at, job_id, checked_at, zones, services, interfaces, ssh_ports)
		VALUES ($1, $2, $3, $4, $5, $6, $7, coalesce($8::jsonb, '[]'), coalesce($9::jsonb, '[]'), coalesce($10::jsonb, '[]'),
			CASE WHEN $8::jsonb IS NULL THEN NULL ELSE $12::timestamptz END, $11, $12, $13::jsonb, $14::jsonb, $15::jsonb, $16::jsonb)
		ON CONFLICT (device_id) DO UPDATE SET backend = EXCLUDED.backend, layer = EXCLUDED.layer, active = EXCLUDED.active,
			version = EXCLUDED.version, persistent = coalesce(EXCLUDED.persistent, linux_firewall_snapshots.persistent),
			available = EXCLUDED.available,
			rules = coalesce($8::jsonb, linux_firewall_snapshots.rules), chains = coalesce($9::jsonb, linux_firewall_snapshots.chains),
			app_profiles = coalesce($10::jsonb, linux_firewall_snapshots.app_profiles),
			zones = CASE WHEN $8::jsonb IS NULL THEN linux_firewall_snapshots.zones ELSE $13::jsonb END,
			services = CASE WHEN $8::jsonb IS NULL THEN linux_firewall_snapshots.services ELSE $14::jsonb END,
			interfaces = CASE WHEN $8::jsonb IS NULL THEN linux_firewall_snapshots.interfaces ELSE $15::jsonb END,
			ssh_ports = CASE WHEN $8::jsonb IS NULL THEN linux_firewall_snapshots.ssh_ports ELSE $16::jsonb END,
			rules_at = CASE WHEN $8::jsonb IS NULL THEN linux_firewall_snapshots.rules_at ELSE EXCLUDED.checked_at END,
			job_id = EXCLUDED.job_id, checked_at = EXCLUDED.checked_at
		WHERE linux_firewall_snapshots.checked_at IS NULL OR linux_firewall_snapshots.checked_at <= EXCLUDED.checked_at`,
		r.Device, res.Backend, res.Layer, res.Active, res.Version, res.Persistent, avail, nilBytes(rules), nilBytes(chains), nilBytes(profiles),
		r.Job, r.StartedAt, zones, services, ifaces, sshPorts); err != nil {
		return err
	}
	if res.Change != nil {
		if err := s.settle(ctx, tx, p.OpID, res.Change.State, res.Change.Deadline, res.Change); err != nil {
			return err
		}
	}
	if p.Action == ActionChangeKeep || p.Action == ActionChangeRevert {
		// The removal is settled (kept, or put back): it has no deadline any more.
		_, err = tx.Exec(ctx, `UPDATE linux_firewall_drift SET revert_deadline = NULL WHERE device_id = $1`, r.Device)
		return err
	}
	if res.Template == nil || p.TemplateID == uuid.Nil {
		return nil
	}
	status, missing := compare(res.Template)
	// A preview is what the removal is judged against; anything else makes it stale.
	// A removal that took something away has a deadline, until the change is kept.
	var previewed, deadline *time.Time
	if res.Template.Mode == ModePreview {
		previewed = &r.StartedAt
	}
	if res.Template.Mode == ModePrune && res.Template.RevertSeconds > 0 {
		d := r.StartedAt.Add(time.Duration(res.Template.RevertSeconds) * time.Second)
		deadline = &d
	}
	extraRules, _ := json.Marshal(nonNil(res.Template.ExtraRules))
	items, _ := json.Marshal(nonNil(res.Template.Items))
	extras, _ := json.Marshal(nonNil(res.Template.Extras))
	_, err = tx.Exec(ctx, `INSERT INTO linux_firewall_drift (device_id, template_id, status, missing, items, extras, job_id, checked_at, extra_rules, previewed_at, revert_deadline)
		SELECT $1::uuid, t.id, $3::text, $4::int, $5::jsonb, $6::jsonb, $7::uuid, $8::timestamptz, $9::jsonb, $10::timestamptz, $11::timestamptz
		FROM linux_firewall_templates t WHERE t.id = $2
		ON CONFLICT (device_id) DO UPDATE SET template_id = EXCLUDED.template_id, status = EXCLUDED.status, missing = EXCLUDED.missing,
			items = EXCLUDED.items, extras = EXCLUDED.extras, job_id = EXCLUDED.job_id, checked_at = EXCLUDED.checked_at,
			extra_rules = EXCLUDED.extra_rules, previewed_at = EXCLUDED.previewed_at, revert_deadline = EXCLUDED.revert_deadline
		WHERE linux_firewall_drift.checked_at <= EXCLUDED.checked_at`,
		r.Device, p.TemplateID, status, missing, items, extras, r.Job, r.StartedAt, extraRules, previewed, deadline)
	return err
}

func nonNil[T any](s []T) []T {
	if s == nil {
		return []T{}
	}
	return s
}

// nilBytes passes an empty slice to SQL as NULL.
func nilBytes(b []byte) any {
	if len(bytes.TrimSpace(b)) == 0 {
		return nil
	}
	return b
}

func nullUUID(id uuid.UUID) *uuid.UUID {
	if id == uuid.Nil {
		return nil
	}
	return &id
}
