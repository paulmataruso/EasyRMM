package hvrelay

import (
	"context"
	"errors"
	"net"
	"net/netip"
	"syscall"
	"time"
)

// dialLiteral is the one dial of this package: a literal address and port that passed the proof, from the host's own address
// on the proof's interface when there is one. The address is spelled with netip, so there is nothing for a resolver to resolve,
// and the socket's control hook checks that the address the operating system is about to connect to is that literal.
func dialLiteral(ctx context.Context, local netip.Addr, zone string, to netip.AddrPort) (net.Conn, error) {
	want := to.String()
	if zone != "" {
		want = netip.AddrPortFrom(to.Addr().WithZone(zone), to.Port()).String()
	}
	d := net.Dialer{Timeout: 15 * time.Second}
	if local.IsValid() {
		d.LocalAddr = &net.TCPAddr{IP: local.AsSlice(), Zone: zone}
	}
	d.Control = func(_, address string, _ syscall.RawConn) error {
		got, err := netip.ParseAddrPort(address)
		if err != nil || got.Addr().WithZone("") != to.Addr() || got.Port() != to.Port() {
			return errors.New("the address being dialed is not the one that was proven")
		}
		return nil
	}
	return d.DialContext(ctx, "tcp", want)
}

// DialLiteral is dialLiteral for the packages that dial a proven guest address too (the SSH install, agent/hvssh): the same dial,
// the same check on the address, so there is one place a guest connection is made.
func DialLiteral(ctx context.Context, local netip.Addr, zone string, to netip.AddrPort) (net.Conn, error) {
	return dialLiteral(ctx, local, zone, to)
}

// AddrOf is the literal address of a connection's remote end, for the re-check after connect.
func AddrOf(a net.Addr) (netip.Addr, bool) { return addrOf(a) }
