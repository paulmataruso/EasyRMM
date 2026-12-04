package grouppolicy

import (
	"fmt"
	"sort"
	"strconv"
	"strings"
	"unicode/utf16"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/admx"
)

// The firewall through the backup-and-import route (ADR-0083 section 4, slice 4 amendment 35). ADR-0083 kept this route for a domain
// where the NetSecurity GPO session fails. A GPO stores its firewall rules in its Registry.pol, under
//
//	Software\Policies\Microsoft\WindowsFirewall\FirewallRules
//
// one REG_SZ value per rule: the value's name is the rule's ID and its data is the rule string of Microsoft's open specification
// [MS-GPFAS] section 2.2.1 ("Firewall Rule and the Firewall Rule Grammar Rule"; the grammar is in its Appendix B):
//
//	RULE = "v" VERSION "|" 1*FIELD     FIELD = TOKEN "=" VALUE "|"
//
// This file reads and changes those strings. A rule is changed token by token, so a token this editor does not know (a service, an
// interface type, an authorisation list) is kept as it was. The Registry.pol is then rebuilt and imported with the engine of section 4
// (the same backup, version check and Import-GPO as Security Settings), so the change reaches the GPO the way the other import edits do.

// AreaFirewall is the firewall rules of a GPO, edited in its Registry.pol.
const AreaFirewall = "firewall"

const (
	pathRegistryPol = "Machine/registry.pol"
	fwRulesKey      = `Software\Policies\Microsoft\WindowsFirewall\FirewallRules`
	fwRuleVersion   = "2.10"
	maxFwRuleBytes  = 2000
)

type fwTok struct{ K, V string }

// fwString is a parsed rule string.
type fwString struct {
	Version string
	Toks    []fwTok
}

func parseFwString(s string) (*fwString, error) {
	if !strings.HasPrefix(s, "v") {
		return nil, fmt.Errorf("a firewall rule string starts with v and a version")
	}
	parts := strings.Split(s[1:], "|")
	out := &fwString{Version: parts[0]}
	for _, p := range parts[1:] {
		if p == "" {
			continue
		}
		k, v, ok := strings.Cut(p, "=")
		if !ok || k == "" {
			return nil, fmt.Errorf("%q is not a token of a firewall rule string", p)
		}
		out.Toks = append(out.Toks, fwTok{k, v})
	}
	return out, nil
}

func (f *fwString) String() string {
	var b strings.Builder
	b.WriteString("v" + f.Version + "|")
	for _, t := range f.Toks {
		b.WriteString(t.K + "=" + t.V + "|")
	}
	return b.String()
}

func (f *fwString) all(keys ...string) []string {
	var out []string
	for _, t := range f.Toks {
		for _, k := range keys {
			if t.K == k {
				out = append(out, t.V)
			}
		}
	}
	return out
}

func (f *fwString) first(k string) string {
	if v := f.all(k); len(v) > 0 {
		return v[0]
	}
	return ""
}

func (f *fwString) drop(keys ...string) {
	var kept []fwTok
	for _, t := range f.Toks {
		keep := true
		for _, k := range keys {
			if t.K == k {
				keep = false
			}
		}
		if keep {
			kept = append(kept, t)
		}
	}
	f.Toks = kept
}

func (f *fwString) add(k string, vs ...string) {
	for _, v := range vs {
		f.Toks = append(f.Toks, fwTok{k, v})
	}
}

var fwProtoNumber = map[string]string{"TCP": "6", "UDP": "17", "ICMPv4": "1", "ICMPv6": "58"}

func fwProtoName(n string) string {
	for k, v := range fwProtoNumber {
		if v == n {
			return k
		}
	}
	return n
}

// Keywords in the editor's words and in the grammar's.
var (
	fwPortKw  = map[string]string{"RPC": "LPort=RPC", "RPCEPMap": "LPort=RPC-EPMap", "Teredo": "LPort=Teredo", "IPHTTPSIn": "LPort2_10=IPHTTPSIn", "IPHTTPSOut": "RPort2_10=IPHTTPSOut"}
	fwAddrKw  = map[string]bool{"LocalSubnet": true, "DNS": true, "DHCP": true, "WINS": true, "DefaultGateway": true}
	fwKwBack  = map[string]string{"RPC-EPMap": "RPCEPMap"}
	fwPortKey = map[string][]string{"local": {"LPort", "LPort2_10"}, "remote": {"RPort", "RPort2_10"}}
)

// FwFields are the fields of a rule a change sets; nil leaves a field as it is. Values are the editor's (the same patterns as the
// session route).
type FwFields struct {
	DisplayName   *string `json:"displayName,omitempty"`
	Description   *string `json:"description,omitempty"`
	Direction     *string `json:"direction,omitempty"`
	Action        *string `json:"action,omitempty"`
	Enabled       *bool   `json:"enabled,omitempty"`
	Profile       *string `json:"profile,omitempty"`
	Protocol      *string `json:"protocol,omitempty"`
	LocalPort     *string `json:"localPort,omitempty"`
	RemotePort    *string `json:"remotePort,omitempty"`
	LocalAddress  *string `json:"localAddress,omitempty"`
	RemoteAddress *string `json:"remoteAddress,omitempty"`
	Program       *string `json:"program,omitempty"`
}

// FwRuleEdit adds a rule (Name empty), changes one (Name is its ID in the GPO) or removes it.
type FwRuleEdit struct {
	Name   string   `json:"name"`
	Remove bool     `json:"remove,omitempty"`
	Fields FwFields `json:"fields"`
}

func fwText(f *fwString) FwRule {
	r := FwRule{
		DisplayName: f.first("Name"), Description: f.first("Desc"), Enabled: strings.EqualFold(f.first("Active"), "TRUE"),
		Action: f.first("Action"), Program: f.first("App"), Protocol: "Any", Profile: "Any",
	}
	if f.first("Dir") == "In" {
		r.Direction = "Inbound"
	} else if f.first("Dir") != "" {
		r.Direction = "Outbound"
	}
	if p := f.all("Profile"); len(p) > 0 {
		r.Profile = strings.Join(p, ",")
	}
	if p := f.first("Protocol"); p != "" {
		r.Protocol = fwProtoName(p)
	}
	join := func(keys ...string) string {
		var out []string
		for _, v := range f.all(keys...) {
			if b, ok := fwKwBack[v]; ok {
				v = b
			}
			out = append(out, v)
		}
		if len(out) == 0 {
			return "Any"
		}
		return strings.Join(out, ",")
	}
	r.LocalPort, r.RemotePort = join("LPort", "LPort2_10"), join("RPort", "RPort2_10")
	r.LocalAddress, r.RemoteAddress = join("LA4", "LA6"), join("RA4", "RA6")
	return r
}

func isV6(s string) bool { return strings.Contains(s, ":") }

func applyFwFields(f *fwString, x FwFields) error {
	if x.DisplayName != nil {
		f.drop("Name")
		f.add("Name", *x.DisplayName)
	}
	if x.Description != nil {
		f.drop("Desc")
		if *x.Description != "" {
			f.add("Desc", *x.Description)
		}
	}
	if x.Direction != nil {
		f.drop("Dir")
		f.add("Dir", map[string]string{"Inbound": "In", "Outbound": "Out"}[*x.Direction])
	}
	if x.Action != nil {
		f.drop("Action")
		f.add("Action", *x.Action)
	}
	if x.Enabled != nil {
		f.drop("Active")
		f.add("Active", map[bool]string{true: "TRUE", false: "FALSE"}[*x.Enabled])
	}
	if x.Profile != nil {
		f.drop("Profile")
		if *x.Profile != "Any" {
			f.add("Profile", strings.Split(*x.Profile, ",")...)
		}
	}
	if x.Protocol != nil {
		f.drop("Protocol")
		if *x.Protocol != "Any" {
			n := *x.Protocol
			if v, ok := fwProtoNumber[n]; ok {
				n = v
			}
			f.add("Protocol", n)
		}
	}
	for side, in := range map[string]*string{"local": x.LocalPort, "remote": x.RemotePort} {
		if in == nil {
			continue
		}
		keys := fwPortKey[side]
		f.drop(keys...)
		if *in == "Any" {
			continue
		}
		for _, item := range strings.Split(*in, ",") {
			if kw, ok := fwPortKw[item]; ok {
				if strings.HasPrefix(kw, "L") != (side == "local") {
					return fmt.Errorf("%s is a %s port keyword", item, map[bool]string{true: "remote", false: "local"}[side == "local"])
				}
				k, v, _ := strings.Cut(kw, "=")
				f.add(k, v)
			} else if strings.Contains(item, "-") {
				f.add(keys[1], item)
			} else {
				f.add(keys[0], item)
			}
		}
	}
	addrs := func(in *string, v4, v6 string, keywords bool) error {
		if in == nil {
			return nil
		}
		f.drop(v4, v6)
		if *in == "Any" {
			return nil
		}
		for _, item := range strings.Split(*in, ",") {
			switch {
			case fwAddrKw[item]:
				if !keywords {
					return fmt.Errorf("%s is for a remote address only", item)
				}
				f.add(v4, item)
				f.add(v6, item)
			case isV6(item):
				f.add(v6, item)
			case !strings.ContainsAny(item[:1], "0123456789"):
				return fmt.Errorf("the import route does not take %q as an address; use an address, a range, a subnet, LocalSubnet, DNS, DHCP, WINS or DefaultGateway", item)
			default:
				f.add(v4, item)
			}
		}
		return nil
	}
	if err := addrs(x.LocalAddress, "LA4", "LA6", false); err != nil {
		return err
	}
	if err := addrs(x.RemoteAddress, "RA4", "RA6", true); err != nil {
		return err
	}
	if x.Program != nil {
		f.drop("App")
		if *x.Program != "Any" {
			f.add("App", *x.Program)
		}
	}
	return nil
}

// checkFwString applies the grammar's rules that tie tokens together: ports only with TCP or UDP, ICMP only with its protocol, and
// no ports with ICMP; and keeps the text free of the separator.
func checkFwString(f *fwString) error {
	proto := f.first("Protocol")
	if len(f.all("LPort", "RPort", "LPort2_10", "RPort2_10")) > 0 && proto != "6" && proto != "17" {
		return fmt.Errorf("ports need the protocol TCP or UDP")
	}
	for _, t := range f.Toks {
		if strings.ContainsAny(t.V, "|\r\n") {
			return fmt.Errorf("a firewall rule's text cannot hold a | or a line break")
		}
	}
	if f.first("Name") == "" {
		return fmt.Errorf("a rule needs a name")
	}
	if len(f.String()) > maxFwRuleBytes {
		return fmt.Errorf("that rule is too long")
	}
	if len(f.all("Action")) != 1 || len(f.all("Dir")) != 1 {
		return fmt.Errorf("a rule needs one action and one direction")
	}
	return nil
}

func utf16z(s string) []byte {
	var b []byte
	for _, u := range utf16.Encode([]rune(s)) {
		b = append(b, byte(u), byte(u>>8)) //nolint:gosec // the two bytes of a UTF-16 unit
	}
	return append(b, 0, 0)
}

func isFwRulesKey(k string) bool { return strings.EqualFold(k, fwRulesKey) }

// FirewallModel is the firewall rules a GPO's Registry.pol holds.
type FirewallModel struct {
	Versions Versions `json:"versions"`
	HasFile  bool     `json:"hasFile"`
	Rules    []FwRule `json:"rules"`
	// Unreadable counts rule values this editor could not parse; they are kept as they are.
	Unreadable int `json:"unreadable"`
}

// BuildFirewallModel reads the rules from the Registry.pol of a backup_read result.
func BuildFirewallModel(br *BackupRead, files map[string][]byte) (*FirewallModel, error) {
	m := &FirewallModel{Versions: br.Versions, Rules: []FwRule{}}
	raw, ok := files[pathRegistryPol]
	m.HasFile = ok
	if !ok {
		return m, nil
	}
	entries, err := admx.ParsePol(raw)
	if err != nil {
		return nil, fmt.Errorf("the GPO's registry policy file could not be read: %w", err)
	}
	for _, e := range entries {
		if !isFwRulesKey(e.Key) || e.Type != admx.RegSZ {
			continue
		}
		s, err := parseFwString(e.Text())
		if err != nil {
			m.Unreadable++
			continue
		}
		r := fwText(s)
		r.Name = e.Value
		m.Rules = append(m.Rules, r)
	}
	sort.SliceStable(m.Rules, func(i, j int) bool {
		return strings.ToLower(m.Rules[i].DisplayName) < strings.ToLower(m.Rules[j].DisplayName)
	})
	return m, nil
}

var fwIDRe = fwNameRe

func editFirewall(set *fileSet, edits []FwRuleEdit) error {
	if len(edits) == 0 || len(edits) > 50 {
		return fmt.Errorf("a change has from 1 to 50 firewall rules")
	}
	var entries []admx.PolEntry
	if raw, ok := set.current(pathRegistryPol); ok {
		var err error
		if entries, err = admx.ParsePol(raw); err != nil {
			return fmt.Errorf("the GPO's registry policy file could not be read: %w", err)
		}
	}
	find := func(name string) int {
		for i, e := range entries {
			if isFwRulesKey(e.Key) && strings.EqualFold(e.Value, name) {
				return i
			}
		}
		return -1
	}
	seen := map[string]bool{}
	for _, ed := range edits {
		if ed.Name != "" && (!fwIDRe.MatchString(ed.Name) || seen[strings.ToLower(ed.Name)]) {
			return fmt.Errorf("%q is not the name of a rule, or is named twice", ed.Name)
		}
		seen[strings.ToLower(ed.Name)] = true
		if err := validateFwFields(ed.Fields); err != nil {
			return err
		}
		i := -1
		if ed.Name != "" {
			if i = find(ed.Name); i < 0 {
				return fmt.Errorf("the GPO has no firewall rule %s", ed.Name)
			}
		}
		if ed.Remove {
			if i < 0 {
				return fmt.Errorf("say which rule to remove")
			}
			entries = append(entries[:i], entries[i+1:]...)
			continue
		}
		var s *fwString
		if i >= 0 {
			var err error
			if s, err = parseFwString(entries[i].Text()); err != nil {
				return fmt.Errorf("rule %s is not a rule string this editor can read; change it in the Group Policy Management Console", ed.Name)
			}
		} else {
			if ed.Fields.DisplayName == nil || ed.Fields.Direction == nil || ed.Fields.Action == nil {
				return fmt.Errorf("a new rule needs a name, a direction and an action")
			}
			s = &fwString{Version: fwRuleVersion}
			s.add("Active", "TRUE")
		}
		if err := applyFwFields(s, ed.Fields); err != nil {
			return err
		}
		if verLess(s.Version, fwRuleVersion) {
			s.Version = fwRuleVersion
		}
		if err := checkFwString(s); err != nil {
			return err
		}
		e := admx.PolEntry{Key: fwRulesKey, Type: admx.RegSZ, Data: utf16z(s.String())}
		if i >= 0 {
			e.Key, e.Value = entries[i].Key, entries[i].Value
			entries[i] = e
		} else {
			e.Value = "{" + strings.ToUpper(uuid.NewString()) + "}"
			entries = append(entries, e)
		}
	}
	set.put(pathRegistryPol, admx.BuildPol(entries))
	return nil
}

func validateFwFields(x FwFields) error {
	if x.Description != nil && len(*x.Description) > 500 {
		return fmt.Errorf("a description is at most 500 characters")
	}
	if x.DisplayName != nil && (*x.DisplayName == "" || len(*x.DisplayName) > 255) {
		return fmt.Errorf("a rule's name is from 1 to 255 characters")
	}
	if x.Direction != nil && *x.Direction != "Inbound" && *x.Direction != "Outbound" {
		return fmt.Errorf("the direction is Inbound or Outbound")
	}
	if x.Action != nil && *x.Action != "Allow" && *x.Action != "Block" {
		return fmt.Errorf("the action is Allow or Block")
	}
	checks := []struct {
		v  *string
		re interface{ MatchString(string) bool }
		n  string
	}{
		{x.Profile, fwProfileRe, "profiles"}, {x.Protocol, fwProtocolRe, "protocol"}, {x.LocalPort, fwPortsRe, "local ports"},
		{x.RemotePort, fwPortsRe, "remote ports"}, {x.LocalAddress, fwAddrsRe, "local addresses"}, {x.RemoteAddress, fwAddrsRe, "remote addresses"},
		{x.Program, fwProgramRe, "program"},
	}
	for _, c := range checks {
		if c.v != nil && !c.re.MatchString(*c.v) {
			return fmt.Errorf("the %s are not in a form a rule takes", c.n)
		}
	}
	return nil
}

func verLess(a, b string) bool {
	pa, pb := strings.SplitN(a, ".", 2), strings.SplitN(b, ".", 2)
	n := func(p []string, i int) int {
		if i >= len(p) {
			return 0
		}
		v, _ := strconv.Atoi(p[i])
		return v
	}
	if n(pa, 0) != n(pb, 0) {
		return n(pa, 0) < n(pb, 0)
	}
	return n(pa, 1) < n(pb, 1)
}
