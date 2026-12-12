package relay

import (
	"net/netip"
	"testing"
)

// The host as the proof of rc.32 found it: its LAN address, the internal switch's address and an IPv6 one; the VM at 10.77.0.11.
var proofHost = hostFacts{
	Addresses:      []string{"2602:f7e3:0:3:ba78:8463:a82d:b2e", "10.77.0.1", "172.16.0.85"},
	GuestAddresses: []string{"10.77.0.11"},
}

// A guest address must be one of the VM's: the host's own addresses are refused, whatever interface they are on.
func TestGuestTargetRefusal(t *testing.T) {
	for _, tc := range []struct {
		name  string
		facts hostFacts
		addr  string
		want  string
	}{
		{"the VM's own address", proofHost, "10.77.0.11", ""},
		{"the host's LAN address", proofHost, "172.16.0.85", "target_not_vm_address"},
		{"the internal switch's address", proofHost, "10.77.0.1", "target_not_vm_address"},
		{"the host's IPv6 address", proofHost, "2602:f7e3:0:3:ba78:8463:a82d:b2e", "target_not_vm_address"},
		{"the host's IPv4 address mapped into IPv6", proofHost, "::ffff:172.16.0.85", "target_not_vm_address"},
		{"an address the host never found for the VM", proofHost, "10.77.0.50", "target_not_vm_address"},
		{"no address found for the VM at all", hostFacts{Addresses: proofHost.Addresses}, "10.77.0.50", "address_unknown"},
		// rc.39 proof 4.3: an unlinked Linux VM was given a session. Hyper-V's own guest OS decides.
		{"a Linux VM at its own address", hostFacts{GuestOS: "linux", Addresses: proofHost.Addresses, GuestAddresses: proofHost.GuestAddresses}, "10.77.0.11", "guest_not_windows"},
		{"a Linux VM, an address that is not its own", hostFacts{GuestOS: "linux", Addresses: proofHost.Addresses}, "10.77.0.50", "guest_not_windows"},
		{"a Windows VM", hostFacts{GuestOS: "windows", Addresses: proofHost.Addresses, GuestAddresses: proofHost.GuestAddresses}, "10.77.0.11", ""},
		{"a VM whose OS Hyper-V does not know", hostFacts{GuestOS: "unknown", Addresses: proofHost.Addresses, GuestAddresses: proofHost.GuestAddresses}, "10.77.0.11", ""},
		{"no address found, and it is the host's", hostFacts{Addresses: proofHost.Addresses}, "172.16.0.85", "target_not_vm_address"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if got := guestTargetRefusal(tc.facts, netip.MustParseAddr(tc.addr)); got != tc.want {
				t.Errorf("got %q, want %q", got, tc.want)
			}
		})
	}
}
