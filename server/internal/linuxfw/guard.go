package linuxfw

import (
	"net/netip"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The refusal codes of the agent guard. The console shows the message of each; the
// script uses the same names in its results.
const (
	// CodeWouldCutAgent is a rule that would stop the agents reaching the server, or
	// their replies reaching the computer.
	CodeWouldCutAgent = "would_cut_agent"
	// CodeRuleChanged is a removal of a rule that is no longer the rule the operator saw.
	CodeRuleChanged = "rule_changed"
	// CodeNeededRule is a removal of a rule the agent's connection, or the way in for SSH,
	// depends on.
	CodeNeededRule = "needed_rule"
)

// The range Linux uses for the local port of an outbound connection when the computer
// does not say otherwise: replies to the agent arrive at one of these.
const ephemeralLow, ephemeralHigh = 32768, 60999

// portsOverlap reports whether a port or range ("443", "8000-8100") touches lo..hi.
func portsOverlap(spec string, lo, hi int) bool {
	l, h, isRange := strings.Cut(spec, "-")
	a, err := strconv.Atoi(l)
	if err != nil {
		return false
	}
	b := a
	if isRange {
		if b, err = strconv.Atoi(h); err != nil {
			return false
		}
	}
	return a <= hi && b >= lo
}

// GuardRule says why a rule must not be added, or "" when it is fine. It looks only
// at what the server knows: the addresses and ports the agents use (eps, and addrs
// as they resolve). The script checks again on the computer with what only it knows.
// An allow rule (and ufw's limit, which allows) is never refused.
func GuardRule(r Rule, eps []agentreach.Endpoint, addrs []netip.Addr) string {
	if r.Action == "allow" || r.Action == "limit" {
		return ""
	}
	// A rule for everything on an interface, with no address, cuts off whatever uses that interface: the agents.
	if r.Protocol == "any" && r.Address == "" && r.Interface != "" && r.Interface != "lo" {
		return "it blocks everything on the network interface " + r.Interface + ", which the agents use to reach the server"
	}
	matchAddr := func() bool { return agentreach.AddressListContains(r.Address, addrs, false) }
	cover := func(p int) bool { return r.Protocol != "any" && agentreach.PortListContains(r.Port, p) }
	switch r.Direction {
	case "out":
		if r.Protocol == "any" && r.Address != "" && matchAddr() {
			return "it blocks every connection to the server's address"
		}
		for _, p := range agentreach.Ports(eps) {
			// The agents use TCP for the server; blocking UDP 443 (QUIC) is allowed.
			if r.Protocol == "tcp" && cover(p) && matchAddr() {
				return "it blocks outbound port " + strconv.Itoa(p) + ", which the agents use to reach the server"
			}
		}
		if r.Address == "" && (cover(53)) {
			return "it blocks outbound port 53, which the agents need to find the server by name"
		}
	case "in":
		// A new rule goes first in its chain, before the rule that lets replies in.
		if r.Protocol == "any" && r.Address != "" && matchAddr() {
			return "it blocks everything from the server's address, including the replies the agents wait for"
		}
		if r.Protocol != "any" && matchAddr() && portsOverlap(r.Port, ephemeralLow, ephemeralHigh) {
			return "it blocks inbound ports " + strconv.Itoa(ephemeralLow) + "-" + strconv.Itoa(ephemeralHigh) + ", where the replies to the agents arrive"
		}
	}
	return ""
}

// GuardErr is GuardRule as the refusal the API gives.
func GuardErr(r Rule, eps []agentreach.Endpoint, addrs []netip.Addr) error {
	why := GuardRule(r, eps, addrs)
	if why == "" {
		return nil
	}
	return apperr.Conflict(CodeWouldCutAgent, "That rule would cut this computer off from EasyRMM: "+why+". Nothing was changed. Limit the rule to other addresses or ports.")
}
