// Package fwpolicy is the server side of the one-click inbound firewall
// wizard (ADR-0101, section 3.6 of the plan): the specification the console
// sends, its hash, the preview that must come first, and the apply and undo
// that go through the device changes (package changes) behind keep-or-revert.
//
// The host does the work; per platform a Backend (the Linux firewall module,
// the Windows firewall module) builds the jobs. This package owns what is
// the same on both: what a specification may say, that nothing is applied
// that was not previewed, and the refusals the server can make on its own.
package fwpolicy

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net/netip"
	"slices"
	"strconv"
	"strings"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
)

// Module is the change module of a policy (device_changes.module).
const Module = "firewall_policy"

// Scopes of a service or port: who it is open to.
const (
	FromAny        = fwcatalog.ScopeAny
	FromLocal      = fwcatalog.ScopeLocal
	FromManagement = fwcatalog.ScopeManagement
	FromCustom     = "custom"
)

// ICMP echo (ping) answers.
const (
	EchoAny        = "any"
	EchoManagement = "management"
	EchoBlock      = "block"
)

// Window of a policy change, in minutes: the default and the limits.
const (
	DefaultMinutes = 10
	MinMinutes     = 5
	MaxMinutes     = 30
)

// AckVirtualNetworks is the acknowledgement a spec needs when it turns the
// virtual networks off and the preview found bridges.
const AckVirtualNetworks = "virtual-networks"

var profiles = []string{"Domain", "Private", "Public"}

// Allow is one library entry the policy allows.
type Allow struct {
	ID        string   `json:"id"`
	From      string   `json:"from"`
	Addresses []string `json:"addresses"`
}

// ExtraPort is a port the library does not list.
type ExtraPort struct {
	Protocol  string   `json:"protocol"`
	Port      string   `json:"port"`
	From      string   `json:"from"`
	Addresses []string `json:"addresses,omitempty"`
}

// Keep is an existing allow rule the wizard leaves alone, or (Disable) turns
// off. Nothing is ever deleted.
type Keep struct {
	Ref     string `json:"ref"`
	Disable bool   `json:"disable"`
}

// Spec is what the console asks for.
type Spec struct {
	OpID            uuid.UUID   `json:"opId"`
	RevertMinutes   int         `json:"revertMinutes"`
	Profiles        []string    `json:"profiles"`
	ICMPEcho        string      `json:"icmpEcho"`
	Services        []Allow     `json:"services"`
	ExtraPorts      []ExtraPort `json:"extraPorts"`
	Management      []string    `json:"management"`
	VirtualNetworks bool        `json:"virtualNetworks"`
	Keep            []Keep      `json:"keep"`
	Acknowledged    []string    `json:"acknowledged"`
}

// HostPorts are the ports the computer really uses for the two services
// whose port is its own choice. They come from the computer, never from the
// library's fallback.
type HostPorts struct {
	SSH []string `json:"ssh"`
	RDP []string `json:"rdp"`
}

// Resolved is a chosen service with the rules it stands for on this host.
type Resolved struct {
	ID        string           `json:"id"`
	From      string           `json:"from"`
	Addresses []string         `json:"addresses,omitempty"`
	Rules     []fwcatalog.Rule `json:"rules"`
}

// Normalize checks a specification for a platform and returns it in its one
// canonical form (so that equal requests have equal hashes).
func Normalize(in Spec, platform string) (Spec, error) {
	f := apperr.Fields{}
	s := in
	if s.RevertMinutes == 0 {
		s.RevertMinutes = DefaultMinutes
	}
	f.Check(s.RevertMinutes >= MinMinutes && s.RevertMinutes <= MaxMinutes, "revertMinutes",
		fmt.Sprintf("The window is %d to %d minutes.", MinMinutes, MaxMinutes))
	if platform == fwcatalog.Windows {
		if len(s.Profiles) == 0 {
			s.Profiles = slices.Clone(profiles)
		}
		s.Profiles = canonProfiles(s.Profiles, f)
	} else {
		s.Profiles = []string{}
	}
	if s.ICMPEcho == "" {
		s.ICMPEcho = EchoAny
	}
	f.Check(slices.Contains([]string{EchoAny, EchoManagement, EchoBlock}, s.ICMPEcho), "icmpEcho", "Choose any, management or block.")
	s.Management = canonAddresses(s.Management, "management", f)
	seen := map[string]bool{}
	s.Services = slices.Clone(s.Services)
	for i := range s.Services {
		sv := &s.Services[i]
		e, ok := fwcatalog.Get(sv.ID)
		if !ok || !slices.Contains(e.Platforms, platform) {
			f.Add("services", "The service "+strconv.Quote(sv.ID)+" is not in the library for this computer.")
			continue
		}
		f.Check(!seen[sv.ID], "services", "The service "+sv.ID+" is listed twice.")
		seen[sv.ID] = true
		if sv.From == "" {
			sv.From = e.Scope
		}
		sv.Addresses = scopeAddresses(sv.From, sv.Addresses, "services", sv.ID, s.Management, f)
	}
	slices.SortFunc(s.Services, func(a, b Allow) int { return strings.Compare(a.ID, b.ID) })
	s.ExtraPorts = slices.Clone(s.ExtraPorts)
	for i := range s.ExtraPorts {
		p := &s.ExtraPorts[i]
		p.Protocol = strings.ToLower(p.Protocol)
		f.Check(p.Protocol == fwcatalog.TCP || p.Protocol == fwcatalog.UDP, "extraPorts", "An extra port is tcp or udp.")
		f.Check(validPort(p.Port), "extraPorts", "A port is 1 to 65535, or a range such as 8000-8100.")
		if p.From == "" {
			p.From = FromAny
		}
		p.Addresses = scopeAddresses(p.From, p.Addresses, "extraPorts", p.Port, s.Management, f)
	}
	slices.SortFunc(s.ExtraPorts, func(a, b ExtraPort) int {
		return strings.Compare(a.Protocol+"/"+a.Port+"/"+a.From, b.Protocol+"/"+b.Port+"/"+b.From)
	})
	s.Keep = slices.Clone(s.Keep)
	for _, k := range s.Keep {
		f.Check(k.Ref != "", "keep", "A kept rule needs its ID.")
	}
	slices.SortFunc(s.Keep, func(a, b Keep) int { return strings.Compare(a.Ref, b.Ref) })
	s.Keep = slices.CompactFunc(s.Keep, func(a, b Keep) bool { return a.Ref == b.Ref })
	s.Acknowledged = slices.Clone(s.Acknowledged)
	slices.Sort(s.Acknowledged)
	s.Acknowledged = slices.Compact(s.Acknowledged)
	if s.Keep == nil {
		s.Keep = []Keep{}
	}
	if s.Acknowledged == nil {
		s.Acknowledged = []string{}
	}
	if s.Services == nil {
		s.Services = []Allow{}
	}
	if s.ExtraPorts == nil {
		s.ExtraPorts = []ExtraPort{}
	}
	if err := f.Err(); err != nil {
		return Spec{}, err
	}
	return s, nil
}

func canonProfiles(in []string, f apperr.Fields) []string {
	var out []string
	for _, p := range profiles {
		for _, v := range in {
			if strings.EqualFold(v, p) {
				out = append(out, p)
				break
			}
		}
	}
	f.Check(len(out) == len(dedupFold(in)), "profiles", "Choose Domain, Private or Public.")
	return out
}

func dedupFold(in []string) []string {
	var out []string
	for _, v := range in {
		v = strings.ToLower(v)
		if !slices.Contains(out, v) {
			out = append(out, v)
		}
	}
	return out
}

// canonAddresses parses addresses and ranges, and returns them sorted and
// without repeats.
func canonAddresses(in []string, field string, f apperr.Fields) []string {
	out := []string{}
	for _, a := range in {
		a = strings.TrimSpace(a)
		if a == "" {
			continue
		}
		if !validAddress(a) {
			f.Add(field, strconv.Quote(a)+" is not an address, a network such as 10.20.0.0/24, or a range such as 10.0.0.5-10.0.0.9.")
			continue
		}
		out = append(out, a)
	}
	slices.Sort(out)
	return slices.Compact(out)
}

func validAddress(a string) bool {
	if _, err := netip.ParsePrefix(a); err == nil {
		return true
	}
	if _, err := netip.ParseAddr(a); err == nil {
		return true
	}
	lo, hi, ok := strings.Cut(a, "-")
	if !ok {
		return false
	}
	l, err1 := netip.ParseAddr(lo)
	h, err2 := netip.ParseAddr(hi)
	return err1 == nil && err2 == nil && l.Is4() == h.Is4() && l.Compare(h) <= 0
}

func scopeAddresses(from string, addrs []string, field, what string, management []string, f apperr.Fields) []string {
	switch from {
	case FromAny, FromLocal:
		f.Check(len(addrs) == 0, field, what+": addresses go with a typed scope only.")
		return []string{}
	case FromManagement:
		f.Check(len(addrs) == 0, field, what+": addresses go with a typed scope only.")
		f.Check(len(management) > 0, field, what+": there is no management network to allow. Add one, or choose another scope.")
		return []string{}
	case FromCustom:
		out := canonAddresses(addrs, field, f)
		f.Check(len(out) > 0, field, what+": type at least one address.")
		return out
	}
	f.Add(field, what+": choose any, local, management or custom.")
	return []string{}
}

func validPort(p string) bool {
	lo, hi, ok := strings.Cut(p, "-")
	n, err := strconv.Atoi(lo)
	if err != nil || n < 1 || n > 65535 {
		return false
	}
	if !ok {
		return true
	}
	m, err := strconv.Atoi(hi)
	return err == nil && m >= n && m <= 65535
}

// Resolve turns the chosen services into rules for this host. A service whose
// port is the host's own (ssh, rdp) is expanded with the host's real ports;
// when the computer has not told them, the call fails: the library's 22 and
// 3389 are never a stand-in, because a policy built on a guess can lock the
// way in.
func Resolve(s Spec, platform string, ports HostPorts) ([]Resolved, error) {
	out := make([]Resolved, 0, len(s.Services))
	for _, sv := range s.Services {
		e, ok := fwcatalog.Get(sv.ID)
		if !ok {
			return nil, apperr.Invalid("services", "The service "+sv.ID+" is not in the library.")
		}
		var host []string
		switch e.Resolve {
		case fwcatalog.ResolveSSH:
			host = ports.SSH
		case fwcatalog.ResolveRDP:
			host = ports.RDP
		}
		if e.Resolve != "" && len(host) == 0 {
			return nil, apperr.Conflict("ports_unknown", "This computer has not reported its "+e.Label+" port yet. Read the computer's firewall first.")
		}
		rules, err := fwcatalog.Expand(sv.ID, platform, host)
		if err != nil {
			return nil, err
		}
		out = append(out, Resolved{ID: sv.ID, From: sv.From, Addresses: sv.Addresses, Rules: rules})
	}
	return out, nil
}

// SpecSha hashes what a preview shows and an apply does: the canonical
// specification (without its operation ID) and the rules it resolved to, so
// a change of the host's ports also needs a new preview.
func SpecSha(s Spec, resolved []Resolved) string {
	s.OpID = uuid.Nil
	b, _ := json.Marshal(struct {
		Spec     Spec       `json:"spec"`
		Resolved []Resolved `json:"resolved"`
	}{s, resolved})
	sum := sha256.Sum256(b)
	return hex.EncodeToString(sum[:])
}
