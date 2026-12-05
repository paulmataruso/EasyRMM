// Package agentreach holds what the firewall modules need to know so they never
// cut a computer off from EasyRMM: where the agents connect (the console's
// address and MeshCentral's, from the server's configuration), and the plain
// questions "does this address list contain that address" and "does this port
// list contain that port". The Windows and Linux firewall modules refuse a rule
// that would stop the EasyRMM agent, the EasyPatch agent or MeshAgent from
// reaching the server.
package agentreach

import (
	"context"
	"net"
	"net/netip"
	"net/url"
	"slices"
	"strconv"
	"strings"
	"time"
)

// Endpoint is one address the agents connect to.
type Endpoint struct {
	Host string
	Port int
}

// String is host:port, the form the Linux script takes.
func (e Endpoint) String() string { return net.JoinHostPort(e.Host, strconv.Itoa(e.Port)) }

// FromURLs makes the endpoints of https URLs (the console's, MeshCentral's),
// without repeats. A URL with no port means 443.
func FromURLs(urls ...*url.URL) []Endpoint {
	var out []Endpoint
	for _, u := range urls {
		if u == nil || u.Hostname() == "" {
			continue
		}
		port := 443
		if p, err := strconv.Atoi(u.Port()); err == nil && p > 0 && p < 65536 {
			port = p
		}
		e := Endpoint{Host: strings.ToLower(u.Hostname()), Port: port}
		if !slices.Contains(out, e) {
			out = append(out, e)
		}
	}
	return out
}

// Ports lists the distinct ports of the endpoints.
func Ports(eps []Endpoint) []int {
	var out []int
	for _, e := range eps {
		if !slices.Contains(out, e.Port) {
			out = append(out, e.Port)
		}
	}
	return out
}

// Lookup resolves a host name; the tests replace it.
var Lookup = func(ctx context.Context, host string) ([]string, error) {
	return net.DefaultResolver.LookupHost(ctx, host)
}

// Addresses are the endpoints' addresses: an address literal as it is, a name as
// it resolves now (two seconds at most for each). A name that does not resolve
// adds nothing; the port still counts.
func Addresses(eps []Endpoint) []netip.Addr {
	var out []netip.Addr
	for _, e := range eps {
		if a, err := netip.ParseAddr(e.Host); err == nil {
			out = append(out, a.Unmap())
			continue
		}
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		names, _ := Lookup(ctx, e.Host)
		cancel()
		for _, n := range names {
			if a, err := netip.ParseAddr(n); err == nil {
				out = append(out, a.Unmap())
			}
		}
	}
	return out
}

// AddressListContains says whether one of the addresses is in a list of
// addresses, subnets and ranges ("10.0.0.1, 10.1.0.0/16, 10.2.0.1-10.2.0.9").
// An empty list, "Any" and "*" contain everything. An item that is not an
// address (a Windows keyword such as Internet, LocalSubnet or DNS, which the
// computer expands) counts as containing them when wide is true.
func AddressListContains(list string, addrs []netip.Addr, wide bool) bool {
	list = strings.TrimSpace(list)
	if list == "" {
		return true
	}
	for _, item := range strings.Split(list, ",") {
		item = strings.TrimSpace(item)
		switch strings.ToLower(item) {
		case "", "any", "*":
			return true
		}
		if p, err := netip.ParsePrefix(item); err == nil {
			for _, a := range addrs {
				if p.Contains(a) {
					return true
				}
			}
			continue
		}
		if a, err := netip.ParseAddr(item); err == nil {
			if slices.Contains(addrs, a.Unmap()) {
				return true
			}
			continue
		}
		if lo, hi, ok := strings.Cut(item, "-"); ok {
			l, e1 := netip.ParseAddr(strings.TrimSpace(lo))
			h, e2 := netip.ParseAddr(strings.TrimSpace(hi))
			if e1 == nil && e2 == nil {
				for _, a := range addrs {
					if a.Compare(l) >= 0 && a.Compare(h) <= 0 {
						return true
					}
				}
				continue
			}
		}
		if wide {
			return true
		}
	}
	return false
}

// PortListContains says whether a list of ports and ranges ("53,443,8000-8100";
// Any, empty and * mean every port) contains the port.
func PortListContains(list string, port int) bool {
	list = strings.TrimSpace(list)
	if list == "" || strings.EqualFold(list, "any") || list == "*" {
		return true
	}
	for _, item := range strings.Split(list, ",") {
		lo, hi, isRange := strings.Cut(strings.TrimSpace(item), "-")
		l, err := strconv.Atoi(strings.TrimSpace(lo))
		if err != nil {
			continue
		}
		h := l
		if isRange {
			if h, err = strconv.Atoi(strings.TrimSpace(hi)); err != nil {
				continue
			}
		}
		if port >= l && port <= h {
			return true
		}
	}
	return false
}
