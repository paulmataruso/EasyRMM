package auditfwd

import (
	"fmt"
	"net"
	"net/netip"
	"syscall"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/netguard"
)

// control is the dialer's address check: link-local and cloud metadata
// addresses are always refused (netguard), and with refusePrivate so are
// private, loopback and unspecified ones.
func control(refusePrivate bool) func(network, address string, c syscall.RawConn) error {
	return func(network, address string, c syscall.RawConn) error {
		if err := netguard.Control(network, address, c); err != nil {
			return err
		}
		if !refusePrivate {
			return nil
		}
		host, _, err := net.SplitHostPort(address)
		if err != nil {
			host = address
		}
		if a, err := netip.ParseAddr(host); err == nil && privateAddr(a) {
			return fmt.Errorf("%s is a private address: an organization's own destination may use one only after a super administrator approves it", a)
		}
		return nil
	}
}

func privateAddr(a netip.Addr) bool {
	a = a.Unmap()
	return a.IsPrivate() || a.IsLoopback() || a.IsUnspecified() || a.IsMulticast()
}

// guardAddress refuses, at setup, an organization's destination on a private
// address unless approved (a host name is judged when it is dialled). The
// platform's destinations may use private addresses: they are a super
// administrator's own.
func (s *Service) guardAddress(o Owner, d Destination, approved bool) error {
	if o.Platform() || approved {
		return nil
	}
	if a, err := netip.ParseAddr(d.Host); err == nil {
		if why := netguard.Refused(a); why != "" {
			return apperr.Invalid("host", "EasyRMM does not connect to "+a.String()+": "+why)
		}
		if privateAddr(a) {
			return apperr.Invalid("host", "is a private address: a super administrator must approve it first")
		}
	}
	return nil
}
