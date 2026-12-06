package linuxfw

import (
	"regexp"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// This file turns each rule a firewall lists into the fields of the rule form (Rule), so that any rule can be
// opened, changed and saved. A rule the form cannot show faithfully (a set of ports, a rate limit, a connection
// state, a chain EasyRMM does not manage) is not editable, and says why: editing it through the form would drop
// what the form cannot hold.

// Why a rule is not editable.
const (
	whyShape = "The form cannot show this rule: it uses something the form has no field for."
	whyChain = "The form changes rules of the input and output chains only."
)

// DescribeAll fills Editable, Fields, Why and Owner of every entry, from its raw text.
func DescribeAll(backend string, entries []RuleEntry) {
	for i := range entries {
		Describe(backend, &entries[i])
	}
}

// Describe fills Editable, Fields, Why and Owner of one entry.
func Describe(backend string, e *RuleEntry) {
	e.Editable, e.Fields, e.Why, e.Owner = false, nil, "", OwnerOther
	var r *Rule
	var why string
	switch backend {
	case "nftables":
		r, e.Owner, why = parseNFT(e.Section, e.Raw)
	case "iptables":
		r, e.Owner, why = parseIPT(e.Section, e.Raw)
	case "ufw":
		r, why = parseUFW(e.Raw)
	case "firewalld":
		r, why = parseFWD(e.ID)
	default:
		why = whyShape
	}
	if r == nil {
		if why == "" {
			why = whyShape
		}
		e.Why = why
		return
	}
	// The rule must pass the form's own checks, or saving it unchanged would be refused.
	if why = checkParsed(backend, r); why != "" {
		e.Why = why
		return
	}
	e.Editable, e.Fields = true, r
}

// checkParsed says why the form would refuse the rule as it is, or "".
func checkParsed(backend string, r *Rule) string {
	c := *r
	f := apperr.Fields{}
	c.Check(f, "", backend)
	for _, msg := range f {
		return msg
	}
	return ""
}

// ---------------------------------------------------------------- tokens

// words splits a rule into words; text in double quotes is one word without its quotes.
func words(s string) []string {
	var out []string
	for i := 0; i < len(s); {
		switch c := s[i]; {
		case c == ' ' || c == '\t':
			i++
		case c == '"':
			j := i + 1
			for j < len(s) && s[j] != '"' {
				if s[j] == '\\' && j+1 < len(s) {
					j++
				}
				j++
			}
			if j > len(s) {
				j = len(s)
			}
			out = append(out, s[i+1:j])
			i = j + 1
		default:
			j := i
			for j < len(s) && s[j] != ' ' && s[j] != '\t' {
				j++
			}
			out = append(out, s[i:j])
			i = j
		}
	}
	return out
}

var (
	tagRE   = regexp.MustCompile(`^easyrmm:([0-9a-f]{12})(?: (.*))?$`)
	polRE   = regexp.MustCompile(`^easyrmm:policy:[0-9a-f]{8}(?: (.*))?$`)
	portRE  = regexp.MustCompile(`^[0-9]{1,5}(-[0-9]{1,5})?$`)
	icmpSet = map[string]bool{"echo-request": true, "echo-reply": true, "destination-unreachable": true, "time-exceeded": true, "parameter-problem": true}
)

// icmpNumbers are the numbers iptables prints for the ICMP types the form offers, by option.
var icmpNumbers = map[string]map[string]string{
	"--icmp-type":   {"8": "echo-request", "0": "echo-reply", "3": "destination-unreachable", "11": "time-exceeded", "12": "parameter-problem"},
	"--icmpv6-type": {"128": "echo-request", "129": "echo-reply", "1": "destination-unreachable", "3": "time-exceeded", "4": "parameter-problem"},
}

// ownerOf reads the tag EasyRMM puts in the comment of the rules it adds: the comment text left, and who owns it.
func ownerOf(comment string) (string, string) {
	if m := polRE.FindStringSubmatch(comment); m != nil {
		return m[1], OwnerPolicy
	}
	if m := tagRE.FindStringSubmatch(comment); m != nil {
		return m[2], OwnerEasyRMM
	}
	return comment, OwnerOther
}

// addrText is an address as the form keeps it: a host route has no mask.
func addrText(a string, v6 bool) string {
	if v6 {
		return strings.TrimSuffix(a, "/128")
	}
	return strings.TrimSuffix(a, "/32")
}

// ---------------------------------------------------------------- nftables

// parseNFT reads a rule of an nftables chain ("FAMILY TABLE CHAIN" is the section).
func parseNFT(section, raw string) (*Rule, string, string) {
	owner := OwnerOther
	sec := strings.Fields(section)
	if len(sec) != 3 || (sec[2] != "input" && sec[2] != "output") || (sec[0] != "inet" && sec[0] != "ip" && sec[0] != "ip6") {
		return nil, owner, whyChain
	}
	r := &Rule{Direction: "in", Protocol: "any"}
	if sec[2] == "output" {
		r.Direction = "out"
	}
	switch sec[0] {
	case "ip":
		r.Family = "ipv4"
	case "ip6":
		r.Family = "ipv6"
	}
	w := words(raw)
	have := func(i int, n int) bool { return i+n < len(w) }
	var comment string
	for i := 0; i < len(w); i++ {
		switch w[i] {
		case "iifname", "oifname":
			if !have(i, 1) || (w[i] == "iifname") != (r.Direction == "in") || r.Interface != "" {
				return nil, owner, whyShape
			}
			r.Interface = w[i+1]
			i++
		case "ip", "ip6":
			if !have(i, 2) || r.Address != "" {
				return nil, owner, whyShape
			}
			switch w[i+1] {
			case "saddr", "daddr":
				if (w[i+1] == "saddr") != (r.Direction == "in") || strings.ContainsAny(w[i+2], "{!") {
					return nil, owner, whyShape
				}
				r.Address = addrText(w[i+2], w[i] == "ip6")
				i += 2
			case "protocol":
				if w[i] != "ip" || w[i+2] != "icmp" || r.Protocol != "any" {
					return nil, owner, whyShape
				}
				r.Protocol = "icmp"
				i += 2
			default:
				return nil, owner, whyShape
			}
		case "meta":
			if !have(i, 2) {
				return nil, owner, whyShape
			}
			switch {
			case w[i+1] == "nfproto" && (w[i+2] == "ipv4" || w[i+2] == "ipv6"):
				r.Family = w[i+2]
			case w[i+1] == "l4proto" && w[i+2] == "ipv6-icmp" && r.Protocol == "any":
				r.Protocol = "icmpv6"
			default:
				return nil, owner, whyShape
			}
			i += 2
		case "tcp", "udp":
			if !have(i, 2) || w[i+1] != "dport" || r.Protocol != "any" || !portRE.MatchString(w[i+2]) {
				return nil, owner, whyShape
			}
			r.Protocol, r.Port = w[i], w[i+2]
			i += 2
		case "icmp", "icmpv6":
			if !have(i, 2) || w[i+1] != "type" || !icmpSet[w[i+2]] || (r.Protocol != "any" && r.Protocol != w[i]) {
				return nil, owner, whyShape
			}
			r.Protocol, r.ICMPType = w[i], w[i+2]
			i += 2
		case "counter":
			// nft prints "counter packets N bytes M": the counts are not part of the rule.
			if have(i, 4) && w[i+1] == "packets" && w[i+3] == "bytes" {
				i += 4
			}
		case "accept":
			r.Action = "allow"
		case "drop":
			r.Action = "deny"
		case "reject":
			r.Action = "reject"
		case "comment":
			if !have(i, 1) || comment != "" {
				return nil, owner, whyShape
			}
			comment = w[i+1]
			i++
		default:
			return nil, owner, whyShape
		}
	}
	if r.Action == "" {
		return nil, owner, whyShape
	}
	r.Comment, owner = ownerOf(comment)
	if r.Protocol == "icmp" || r.Protocol == "icmpv6" {
		r.Port = ""
	}
	if r.Address != "" {
		// The address says the IP version; a rule with both would only repeat it.
		r.Family = ""
	}
	return r, owner, ""
}

// ---------------------------------------------------------------- iptables

// parseIPT reads a rule of iptables ("FAMILY filter CHAIN" is the section, the rule's text follows the chain).
func parseIPT(section, raw string) (*Rule, string, string) {
	owner := OwnerOther
	sec := strings.Fields(section)
	if len(sec) != 3 || (sec[2] != "INPUT" && sec[2] != "OUTPUT") || (sec[0] != "v4" && sec[0] != "v6") {
		return nil, owner, whyChain
	}
	v6 := sec[0] == "v6"
	r := &Rule{Direction: "in", Protocol: "any"}
	if sec[2] == "OUTPUT" {
		r.Direction = "out"
	}
	if v6 {
		r.Family = "ipv6"
	} else {
		r.Family = "ipv4"
	}
	w := words(raw)
	if len(w) == 0 || w[0] != sec[2] {
		return nil, owner, whyShape
	}
	w = w[1:]
	var comment string
	for i := 0; i < len(w); i++ {
		arg := func() (string, bool) {
			if i+1 >= len(w) || strings.HasPrefix(w[i+1], "!") {
				return "", false
			}
			i++
			return w[i], true
		}
		switch w[i] {
		case "-s", "-d":
			v, ok := arg()
			if !ok || (w[i-1] == "-s") != (r.Direction == "in") || r.Address != "" {
				return nil, owner, whyShape
			}
			r.Address = addrText(v, v6)
		case "-i", "-o":
			v, ok := arg()
			if !ok || (w[i-1] == "-i") != (r.Direction == "in") || strings.ContainsAny(v, "+") {
				return nil, owner, whyShape
			}
			r.Interface = v
		case "-p":
			v, ok := arg()
			if !ok || r.Protocol != "any" {
				return nil, owner, whyShape
			}
			switch v {
			case "tcp", "udp":
				r.Protocol = v
			case "icmp":
				r.Protocol = "icmp"
			case "ipv6-icmp", "icmpv6":
				r.Protocol = "icmpv6"
			default:
				return nil, owner, whyShape
			}
		case "-m":
			v, ok := arg()
			if !ok || (v != "tcp" && v != "udp" && v != "comment" && v != "icmp" && v != "icmp6") {
				return nil, owner, whyShape
			}
		case "--dport":
			v, ok := arg()
			v = strings.ReplaceAll(v, ":", "-")
			if !ok || (r.Protocol != "tcp" && r.Protocol != "udp") || !portRE.MatchString(v) {
				return nil, owner, whyShape
			}
			r.Port = v
		case "--icmp-type", "--icmpv6-type":
			v, ok := arg()
			// iptables prints the type as a number.
			if n, named := icmpNumbers[w[i-1]][v]; named {
				v = n
			}
			if !ok || !icmpSet[v] {
				return nil, owner, whyShape
			}
			r.ICMPType = v
		case "--comment":
			v, ok := arg()
			if !ok || comment != "" {
				return nil, owner, whyShape
			}
			comment = v
		case "-j":
			v, ok := arg()
			if !ok || r.Action != "" {
				return nil, owner, whyShape
			}
			switch v {
			case "ACCEPT":
				r.Action = "allow"
			case "DROP":
				r.Action = "deny"
			case "REJECT":
				r.Action = "reject"
				// iptables prints the default reject type; any other is something the form cannot hold.
				def := "icmp-port-unreachable"
				if v6 {
					def = "icmp6-port-unreachable"
				}
				if i+2 < len(w) && w[i+1] == "--reject-with" && w[i+2] == def {
					i += 2
				}
			default:
				return nil, owner, whyShape
			}
		default:
			return nil, owner, whyShape
		}
	}
	if r.Action == "" || (r.Port != "" && r.Protocol != "tcp" && r.Protocol != "udp") {
		return nil, owner, whyShape
	}
	r.Comment, owner = ownerOf(comment)
	if r.Address != "" {
		r.Family = ""
	}
	return r, owner, ""
}

// ---------------------------------------------------------------- ufw

var (
	ufwActionRE = regexp.MustCompile(`^(.*?) (ALLOW|DENY|REJECT|LIMIT)(?: (IN|OUT|FWD))? (.*)$`)
	ufwPortRE   = regexp.MustCompile(`^([0-9]{1,5}(?::[0-9]{1,5})?)(?:/(tcp|udp))?$`)
)

// parseUFW reads a line of `ufw status numbered`: "TO ACTION [DIRECTION] FROM". A rule ufw added for both IPv4
// and IPv6 is listed once.
func parseUFW(raw string) (*Rule, string) {
	text, comment, _ := strings.Cut(raw, " # ")
	text = strings.TrimSpace(strings.ReplaceAll(strings.ReplaceAll(text, "(v6)", ""), "(out)", ""))
	m := ufwActionRE.FindStringSubmatch(text)
	if m == nil {
		return nil, whyShape
	}
	to, act, dir, from := strings.Fields(m[1]), m[2], m[3], strings.Fields(m[4])
	r := &Rule{Direction: "in", Protocol: "any", Comment: strings.TrimSpace(comment)}
	switch act {
	case "ALLOW":
		r.Action = "allow"
	case "DENY":
		r.Action = "deny"
	case "REJECT":
		r.Action = "reject"
	case "LIMIT":
		r.Action = "limit"
	}
	switch dir {
	case "OUT":
		r.Direction = "out"
	case "FWD":
		return nil, "The form changes rules for traffic to and from this computer, not routed traffic."
	}
	// "on IFACE" can follow either side.
	cut := func(w []string) ([]string, string) {
		for i := 0; i+1 < len(w); i++ {
			if w[i] == "on" {
				return append(append([]string{}, w[:i]...), w[i+2:]...), w[i+1]
			}
		}
		return w, ""
	}
	var i1, i2 string
	to, i1 = cut(to)
	from, i2 = cut(from)
	r.Interface = i1 + i2
	if i1 != "" && i2 != "" {
		return nil, whyShape
	}
	// An inbound rule has its remote address in "from" and the port in "to"; an outbound one has them both in "to"
	// ("ADDRESS PORT", "ADDRESS" or "PORT") and "Anywhere" in "from".
	var local []string
	if r.Direction == "out" {
		if len(from) != 1 || from[0] != "Anywhere" {
			return nil, whyShape
		}
		local = to
		if len(local) == 2 || (len(local) == 1 && isAddr(local[0])) {
			a, ok := normalizeAddress(local[0])
			if !ok {
				return nil, whyShape
			}
			r.Address, local = a, local[1:]
			if len(local) == 0 {
				local = []string{"Anywhere"}
			}
		}
	} else {
		if len(from) != 1 {
			return nil, whyShape
		}
		if from[0] != "Anywhere" {
			a, ok := normalizeAddress(from[0])
			if !ok {
				return nil, whyShape
			}
			r.Address = a
		}
		local = to
	}
	if len(local) != 1 {
		return nil, whyShape
	}
	switch p := local[0]; {
	case p == "Anywhere":
	case ufwPortRE.MatchString(p):
		pm := ufwPortRE.FindStringSubmatch(p)
		r.Port = strings.ReplaceAll(pm[1], ":", "-")
		r.Protocol = pm[2]
		if r.Protocol == "" {
			// A rule for a port without a protocol covers tcp and udp; the form has one protocol per rule.
			return nil, "The form shows one protocol per rule; this rule covers tcp and udp."
		}
	default:
		// An application profile name (one word here; names with spaces are listed with them).
		r.Service = p
	}
	if r.Service == "" && r.Protocol == "any" && r.Address == "" && r.Interface == "" {
		return nil, whyShape
	}
	// A rule the list shows only as its IPv6 twin is a rule for IPv6 alone (ufw lists a rule for both versions once).
	if strings.Contains(strings.SplitN(raw, " # ", 2)[0], "(v6)") && r.Address == "" {
		r.Family = "ipv6"
	}
	return r, ""
}

// ---------------------------------------------------------------- firewalld

var richWordRE = regexp.MustCompile(`([a-z-]+)(?:="([^"]*)")?`)

// parseFWD reads a firewalld rule from its id, "ZONE|KIND|VALUE" (the kinds are port, service and rich).
func parseFWD(id string) (*Rule, string) {
	parts := strings.SplitN(id, "|", 3)
	if len(parts) != 3 {
		return nil, whyShape
	}
	zone, kind, v := parts[0], parts[1], parts[2]
	r := &Rule{Action: "allow", Direction: "in", Protocol: "any", Zone: zone}
	switch kind {
	case "service":
		r.Service = v
		return r, ""
	case "port":
		p, proto, ok := strings.Cut(v, "/")
		if !ok || (proto != "tcp" && proto != "udp") || !portRE.MatchString(p) {
			return nil, whyShape
		}
		r.Protocol, r.Port = proto, p
		return r, ""
	case "rich":
		return parseRich(r, v)
	}
	return nil, whyShape
}

// parseRich reads the rich rules the form can write: family, source address, a service or a port or an ICMP type,
// and a verdict.
func parseRich(r *Rule, v string) (*Rule, string) {
	if !strings.HasPrefix(v, "rule ") {
		return nil, whyShape
	}
	var port, proto, icmp string
	ms := richWordRE.FindAllStringSubmatch(strings.TrimPrefix(v, "rule "), -1)
	for i := 0; i < len(ms); i++ {
		key, val := ms[i][1], ms[i][2]
		switch {
		case key == "family" && (val == "ipv4" || val == "ipv6"):
			r.Family = val
		case key == "source" && i+1 < len(ms) && ms[i+1][1] == "address":
			r.Address, i = ms[i+1][2], i+1
		case key == "service" && i+1 < len(ms) && ms[i+1][1] == "name":
			r.Service, i = ms[i+1][2], i+1
		case key == "port" && i+2 < len(ms) && ms[i+1][1] == "port" && ms[i+2][1] == "protocol":
			// firewalld prints "port port=.. protocol=..": the first "port" has no value.
			port, proto, i = ms[i+1][2], ms[i+2][2], i+2
		case key == "icmp-type" && i+1 < len(ms) && ms[i+1][1] == "name":
			icmp, i = ms[i+1][2], i+1
		case key == "accept" && val == "":
			r.Action = "allow"
		case key == "drop" && val == "":
			r.Action = "deny"
		case key == "reject" && val == "":
			r.Action = "reject"
		default:
			return nil, whyShape
		}
	}
	switch {
	case port != "":
		if (proto != "tcp" && proto != "udp") || !portRE.MatchString(port) || r.Service != "" || icmp != "" {
			return nil, whyShape
		}
		r.Protocol, r.Port = proto, port
	case icmp != "":
		if !icmpSet[icmp] || r.Service != "" {
			return nil, whyShape
		}
		r.Protocol, r.ICMPType = "icmp", icmp
		if r.Family == "ipv6" || strings.Contains(r.Address, ":") {
			r.Protocol = "icmpv6"
		}
	case r.Service == "" && r.Address == "":
		return nil, whyShape
	}
	if r.Address != "" {
		a, ok := normalizeAddress(r.Address)
		if !ok {
			return nil, whyShape
		}
		r.Address, r.Family = a, ""
	}
	return r, ""
}

// isAddr reports whether s is an IP address or range.
func isAddr(s string) bool {
	_, ok := normalizeAddress(s)
	return ok
}
