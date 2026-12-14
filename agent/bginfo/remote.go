package bginfo

import (
	"encoding/binary"
	"net/netip"
)

// parseRemoteAddress reads a WINSTATIONREMOTEADDRESS: a 16-bit family, then a union whose IPv4 member is a big-endian port, the
// address and padding. The union is 4-byte aligned, so the port sits at offset 4 and the address at 8; if that address is empty the
// struct may be packed (port at 2, address at 4), which is tried second. Only IPv4 (family 2) is read: the agent's relay dials
// 127.0.0.1, so no other address is ever the one wanted. Anything else gives the zero value.
func parseRemoteAddress(b []byte) netip.AddrPort {
	if len(b) < 8 || binary.LittleEndian.Uint16(b) != 2 {
		return netip.AddrPort{}
	}
	read := func(portAt, addrAt int) netip.AddrPort {
		if len(b) < addrAt+4 {
			return netip.AddrPort{}
		}
		a := netip.AddrFrom4([4]byte(b[addrAt : addrAt+4]))
		if a.IsUnspecified() {
			return netip.AddrPort{}
		}
		return netip.AddrPortFrom(a, binary.BigEndian.Uint16(b[portAt:]))
	}
	if ap := read(4, 8); ap.IsValid() {
		return ap
	}
	return read(2, 4)
}
