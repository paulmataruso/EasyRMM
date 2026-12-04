package auditfwd

import (
	"context"
	"net"
	"net/netip"
	"syscall"

	"github.com/paulmataruso/easyrmm/server/internal/addrpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/netguard"
)

// control is the dialer's address check: link-local and cloud metadata
// addresses are always refused (netguard), and an organization's destination
// (strict, ADR-0053's organization policy) also refuses private networks, the
// server's own networks and addresses, loopback and reserved ranges, unless the
// address was approved.
func control(strict *addrpolicy.Policy) func(network, address string, c syscall.RawConn) error {
	return func(network, address string, c syscall.RawConn) error {
		if err := netguard.Control(network, address, c); err != nil {
			return err
		}
		if strict == nil {
			return nil
		}
		return strict.Control(network, address, c)
	}
}

// env is the address policy's view of the server's networks, as far as it is
// known: nothing until SetEnvironment.
func (s *Service) env() addrpolicy.Env {
	if s.environment == nil {
		return addrpolicy.Env{}
	}
	return s.environment.Snapshot()
}

// strict is the organization policy for a destination of an organization: the
// prefixes a super administrator approved are the only private or local
// addresses it may reach. A platform destination has none.
func (s *Service) strict(org bool, approved []string) *addrpolicy.Policy {
	if !org {
		return nil
	}
	ps, _ := addrpolicy.ParsePrefixes(approved)
	return &addrpolicy.Policy{Mode: addrpolicy.Organization, Approved: ps, Env: s.env()}
}

// guardAddress refuses, at setup, an organization's destination on an address
// that no approval could allow (link-local, cloud metadata, loopback, the
// server itself, reserved ranges). A private or local address is stored but not
// dialed until a super administrator approves it (the dialer refuses it, and
// says so); the platform's destinations may use private addresses, which are
// a super administrator's own.
func (s *Service) guardAddress(o Owner, d Destination, approved []string) error {
	if o.Platform() {
		return nil
	}
	a, err := netip.ParseAddr(d.Host)
	if err != nil {
		return nil //nolint:nilerr // a host name is checked when it is resolved
	}
	env := s.env()
	ps, _ := addrpolicy.ParsePrefixes(approved)
	if why := addrpolicy.Refuse(&env, addrpolicy.Organization, a, ps); why != "" && why != addrpolicy.ReasonApproval {
		return apperr.Invalid("host", "EasyRMM does not connect to "+a.String()+": "+why)
	}
	return nil
}

// resolveApproval is the addresses an approval covers: the host if it is an
// address, else every address its name resolves to now, each as a single
// address. A name that gives none cannot be approved.
func resolveApproval(host string) ([]string, error) {
	if a, err := netip.ParseAddr(host); err == nil {
		return []string{a.Unmap().String()}, nil
	}
	addrs, err := net.DefaultResolver.LookupIPAddr(context.Background(), host)
	if err != nil || len(addrs) == 0 {
		return nil, apperr.Invalid("host", "The name does not resolve to an address, so there is nothing to approve.")
	}
	var out []string
	for _, ia := range addrs {
		if a, ok := netip.AddrFromSlice(ia.IP); ok {
			out = append(out, a.Unmap().String())
		}
	}
	return out, nil
}
