package bginfo

import (
	"net/netip"
	"testing"
)

func TestParseRemoteAddress(t *testing.T) {
	aligned := make([]byte, 32)
	aligned[0] = 2
	aligned[4], aligned[5] = 0xC3, 0x7B // 50043
	copy(aligned[8:], []byte{127, 0, 0, 1})
	packed := make([]byte, 32)
	packed[0] = 2
	packed[2], packed[3] = 0xC3, 0x7B
	copy(packed[4:], []byte{172, 16, 0, 45})
	v6 := make([]byte, 32)
	v6[0] = 23
	for _, c := range []struct {
		name string
		in   []byte
		want netip.AddrPort
	}{
		{"aligned", aligned, netip.MustParseAddrPort("127.0.0.1:50043")},
		{"packed", packed, netip.MustParseAddrPort("172.16.0.45:50043")},
		{"ipv6", v6, netip.AddrPort{}},
		{"short", aligned[:6], netip.AddrPort{}},
		{"empty", nil, netip.AddrPort{}},
		{"no address", append([]byte{2, 0}, make([]byte, 30)...), netip.AddrPort{}},
	} {
		if got := parseRemoteAddress(c.in); got != c.want {
			t.Errorf("%s: got %v, want %v", c.name, got, c.want)
		}
	}
}
