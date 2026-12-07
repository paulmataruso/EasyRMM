package hvrelay

import (
	"context"
	"errors"
	"io"
	"log/slog"
	"net/netip"
	"testing"
)

func newLogger(w io.Writer) *slog.Logger {
	return slog.New(slog.NewTextHandler(w, &slog.HandlerOptions{Level: slog.LevelDebug}))
}

func guestReq(addr string, port int) Request {
	return Request{Kind: "guest_rdp", VMID: winVM, Address: addr, Port: port}
}

func winHost(t testing.TB) *fakeHost {
	return &fakeHost{snap: fixture(t, "cim.hv-win-a.running.kvp-ok.json")}
}

func code(r *Refusal) string {
	if r == nil {
		return ""
	}
	return r.Code
}

// The VM's own address, proven by the host's neighbor table and the VM's MAC (the real capture): accepted, and the dial is
// bound to the host's own address on the VM's switch.
func TestGuestAddressProven(t *testing.T) {
	h := winHost(t)
	p, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true)
	if r != nil {
		t.Fatal(r.Code)
	}
	if p.Addr != netip.MustParseAddr("10.77.0.11") || p.MAC != "00155d005505" || p.If.Index != vSwitchIf || p.Source != netip.MustParseAddr("10.77.0.1") {
		t.Fatalf("%+v", p)
	}
	if len(h.resolved) != 0 {
		t.Fatal("an ARP request was made though the table had the entry")
	}
	// The Linux guest, whose KVP daemon is absent: the host's view alone proves it.
	l := &fakeHost{snap: fixture(t, "cim.hv-lin-a.running.no-kvp-daemon.json")}
	req := Request{Kind: "guest_rdp", VMID: linVM, Address: "10.77.0.12"}
	if _, r := AuthorizeGuest(context.Background(), l, req, true); r != nil {
		t.Fatal(r.Code)
	}
}

// Every address the plan's section 5.2 lists (and the guest forgeries of rule 10) is refused, whatever the neighbor table
// says: a guest that reports the host's own address, a LAN address, the metadata addresses and mapped or loopback forms.
func TestForgedAndDeniedAddresses(t *testing.T) {
	cases := map[string]string{
		"127.0.0.1":                    "target_not_vm_address",
		"127.1.2.3":                    "target_not_vm_address",
		"::1":                          "target_not_vm_address",
		"0.0.0.0":                      "target_not_vm_address",
		"0.1.2.3":                      "target_not_vm_address",
		"::":                           "target_not_vm_address",
		"255.255.255.255":              "target_not_vm_address",
		"224.0.0.251":                  "target_not_vm_address",
		"ff02::1":                      "target_not_vm_address",
		"169.254.169.254":              "target_not_vm_address",
		"169.254.1.1":                  "target_not_vm_address",
		"168.63.129.16":                "target_not_vm_address",
		"::ffff:127.0.0.1":             "target_not_vm_address",
		"::ffff:10.77.0.11":            "target_not_vm_address", // mapped, even for the VM's own address
		"::ffff:7f00:1":                "target_not_vm_address",
		"64:ff9b::a4d:b":               "target_not_vm_address", // NAT64
		"2002:a4d:b::1":                "target_not_vm_address", // 6to4
		"fe80::1":                      "target_not_vm_address", // link-local without its zone
		"fe80::1%99":                   "address_unknown",       // another interface's zone: no entry there
		"10.77.0.1":                    "target_not_vm_address", // the host's own address on the VM's switch
		"172.16.0.85":                  "target_not_vm_address", // the host's LAN address
		"172.16.0.5":                   "target_not_vm_address", // a host-LAN machine the guest claims
		"192.168.1.1":                  "target_not_vm_address",
		"10.77.0.12":                   "target_not_vm_address", // the other VM: its MAC is not this VM's
		"10.77.0.13":                   "address_unknown",       // on the link, no usable entry
		"10.77.0.11%eth0":              "target_not_vm_address", // a zone on IPv4
		"evil.example":                 "target_not_vm_address", // no name, no resolver
		"localhost":                    "target_not_vm_address",
		"10.77.0.11:3389":              "target_not_vm_address",
		"[::1]":                        "target_not_vm_address",
		"10.77.0.0/24":                 "target_not_vm_address",
		" 10.77.0.11":                  "target_not_vm_address",
		"10.77.0.11 ":                  "target_not_vm_address",
		"":                             "target_not_vm_address",
		"0x0a4d000b":                   "target_not_vm_address",
		"010.077.000.011":              "target_not_vm_address",
		"fe80::9f95:c7a6:1611:19c4%12": "address_unknown", // the guest's own link-local, right zone, but no entry in the table
	}
	for addr, want := range cases {
		h := winHost(t)
		_, r := AuthorizeGuest(context.Background(), h, guestReq(addr, 0), true)
		if code(r) != want {
			t.Errorf("%q: got %q, want %q", addr, code(r), want)
		}
	}
}

// A guest claiming a host-LAN address cannot be proved even if an entry for it exists on the VM's switch with another MAC.
func TestMACMismatchRefused(t *testing.T) {
	h := winHost(t)
	for i := range h.snap.Neighbors {
		if h.snap.Neighbors[i].Addr == netip.MustParseAddr("10.77.0.11") {
			h.snap.Neighbors[i].MAC = "00155d0000ff"
		}
	}
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true); code(r) != "target_not_vm_address" {
		t.Fatal(code(r))
	}
	// The same entry with a MAC written another way is still the VM's.
	h = winHost(t)
	for i := range h.snap.Neighbors {
		if h.snap.Neighbors[i].Addr == netip.MustParseAddr("10.77.0.11") {
			h.snap.Neighbors[i].MAC = "00-15-5D-00-55-05"
		}
	}
	h.snap.Neighbors[0].MAC = ""
	// (the stored form is normalised on parse; here the raw form is compared after normMAC)
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true); r != nil {
		t.Fatal(code(r))
	}
}

// The entry's state decides: an unreachable or incomplete row proves nothing.
func TestNeighborStates(t *testing.T) {
	for state, want := range map[int]string{0: "address_unknown", 1: "address_unknown", 2: "", 3: "", 4: "", 5: "", 6: ""} {
		h := winHost(t)
		for i := range h.snap.Neighbors {
			if h.snap.Neighbors[i].Addr == netip.MustParseAddr("10.77.0.11") {
				h.snap.Neighbors[i].State = state
			}
		}
		_, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true)
		if code(r) != want {
			t.Errorf("state %d: %q", state, code(r))
		}
	}
}

func TestVMStateAndSwitch(t *testing.T) {
	cases := []struct {
		name string
		mod  func(*Snapshot)
		want string
	}{
		{"off", func(s *Snapshot) { s.VM.State = "Off" }, "vm_not_running"},
		{"saved", func(s *Snapshot) { s.VM.State = "Saved" }, "vm_not_running"},
		{"saved", func(s *Snapshot) { s.VM.State = "Saved" }, "vm_not_running"},
		{"starting", func(s *Snapshot) { s.VM.State = "Starting" }, "vm_not_running"},
		{"unknown", func(s *Snapshot) { s.VM.State = "" }, "vm_not_running"},
		{"critical is ok", func(s *Snapshot) { s.VM.State = "RunningCritical" }, ""},
		{"shielded", func(s *Snapshot) { s.VM.Shielded = true }, "shielded_vm"},
		{"not on this host", func(s *Snapshot) { s.VM = nil }, "not_found"},
		{"other VM id", func(s *Snapshot) { s.VM.ID = linVM }, "not_found"},
		{"private switch", func(s *Snapshot) { s.VM.Adapters[0].SwitchType = "private" }, "no_host_path"},
		{"no switch", func(s *Snapshot) { s.VM.Adapters[0].Switch = "" }, "no_host_path"},
		{"host has no interface there", func(s *Snapshot) { s.Ifs[0].Switch = "" }, "no_host_path"},
		{"no adapters", func(s *Snapshot) { s.VM.Adapters = nil }, "no_host_path"},
	}
	for _, c := range cases {
		h := winHost(t)
		c.mod(&h.snap)
		_, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true)
		if code(r) != c.want {
			t.Errorf("%s: %q, want %q", c.name, code(r), c.want)
		}
	}
	h := winHost(t)
	h.err = errors.New("boom")
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true); code(r) != "address_unknown" {
		t.Fatal(code(r))
	}
	// The console takes the same state rules.
	for _, st := range []string{"Off", "Saved", ""} {
		s := fixture(t, "cim.hv-win-a.running.kvp-ok.json")
		s.VM.State = st
		if code(CheckConsole(s, winVM)) != "vm_not_running" {
			t.Errorf("console %q", st)
		}
	}
	// Paused is admitted (the spike, and the contract's accepted states).
	for _, st := range []string{"Running", "RunningCritical", "Paused"} {
		s := fixture(t, "cim.hv-win-a.running.kvp-ok.json")
		s.VM.State = st
		if CheckConsole(s, winVM) != nil {
			t.Errorf("console %q refused", st)
		}
	}
	if CheckConsole(fixture(t, "cim.hv-win-a.running.kvp-ok.json"), "{"+winVM+"}") != nil {
		t.Error("braces on the ID")
	}
}

func TestPorts(t *testing.T) {
	for port, ok := range map[int]bool{0: true, 3389: true, 8080: true, 1: true, 65535: true, 2179: false, -1: false, 65536: false, 70000: false} {
		h := winHost(t)
		_, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", port), true)
		if (r == nil) != ok {
			t.Errorf("port %d: %q", port, code(r))
		}
	}
}

// The server's own address and anything the caller marks is never a guest target, even when proven.
func TestServerAddressDenied(t *testing.T) {
	h := winHost(t)
	req := guestReq("10.77.0.11", 0)
	req.Deny = []netip.Addr{netip.MustParseAddr("::ffff:10.77.0.11")}
	if _, r := AuthorizeGuest(context.Background(), h, req, true); code(r) != "target_not_vm_address" {
		t.Fatal(code(r))
	}
}

// With no entry in the table the host makes one ARP request from its own address on the VM's switch, then reads again.
func TestResolveOnce(t *testing.T) {
	h := winHost(t)
	var kept []Neighbor
	for _, n := range h.snap.Neighbors {
		if n.Addr != netip.MustParseAddr("10.77.0.11") {
			kept = append(kept, n)
		}
	}
	h.snap.Neighbors = kept
	h.afterResolve = &Neighbor{Addr: netip.MustParseAddr("10.77.0.11"), MAC: "00155d005505", IfIndex: vSwitchIf, State: 5}
	p, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true)
	if r != nil {
		t.Fatal(r.Code)
	}
	if len(h.resolved) != 1 || h.resolved[0] != p.Addr || h.sources[0] != netip.MustParseAddr("10.77.0.1") {
		t.Fatalf("%v %v", h.resolved, h.sources)
	}
	// An answer from another machine (a different MAC) is not the VM.
	h = winHost(t)
	h.snap.Neighbors = kept
	h.afterResolve = &Neighbor{Addr: netip.MustParseAddr("10.77.0.11"), MAC: "aabbccddeeff", IfIndex: vSwitchIf, State: 5}
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), true); code(r) != "target_not_vm_address" {
		t.Fatal(code(r))
	}
	// The re-check never makes a request.
	h = winHost(t)
	h.snap.Neighbors = kept
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("10.77.0.11", 0), false); code(r) != "address_unknown" || len(h.resolved) != 0 {
		t.Fatal(code(r))
	}
	// An address off the VM's link is never asked about.
	h = winHost(t)
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("192.168.5.5", 0), true); code(r) != "target_not_vm_address" || len(h.resolved) != 0 {
		t.Fatal(code(r))
	}
}

// A link-local IPv6 address is allowed only with the zone of the interface the proof holds on.
func TestLinkLocalIPv6(t *testing.T) {
	ll := netip.MustParseAddr("fe80::9f95:c7a6:1611:19c4")
	mk := func() *fakeHost {
		h := winHost(t)
		h.snap.Neighbors = append(h.snap.Neighbors, Neighbor{Addr: ll, MAC: "00155d005505", IfIndex: vSwitchIf, State: 4})
		return h
	}
	for zone, want := range map[string]string{"12": "", vAlias: "target_not_vm_address", "13": "target_not_vm_address", "": "target_not_vm_address", "Ethernet": "target_not_vm_address"} {
		addr := ll.String()
		if zone != "" {
			addr += "%" + zone
		}
		p, r := AuthorizeGuest(context.Background(), mk(), guestReq(addr, 0), true)
		if code(r) != want {
			t.Errorf("zone %q: %q", zone, code(r))
		}
		if r == nil && (p.Zone != zone || p.Source != netip.MustParseAddr("fe80::1:2:3:4")) {
			t.Errorf("%+v", p)
		}
	}
	// APIPA: only where the host's own vNIC on that link holds an APIPA address too.
	h := winHost(t)
	h.snap.Neighbors = append(h.snap.Neighbors, Neighbor{Addr: netip.MustParseAddr("169.254.7.7"), MAC: "00155d005505", IfIndex: vSwitchIf, State: 4})
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("169.254.7.7", 0), true); code(r) != "target_not_vm_address" {
		t.Fatal(code(r))
	}
	h.snap.Ifs[0].Addrs = append(h.snap.Ifs[0].Addrs, netip.MustParsePrefix("169.254.7.1/16"))
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("169.254.7.7", 0), true); r != nil {
		t.Fatal(code(r))
	}
	// 169.254.169.254 stays refused there.
	h.snap.Neighbors = append(h.snap.Neighbors, Neighbor{Addr: netip.MustParseAddr("169.254.169.254"), MAC: "00155d005505", IfIndex: vSwitchIf, State: 4})
	if _, r := AuthorizeGuest(context.Background(), h, guestReq("169.254.169.254", 0), true); code(r) != "target_not_vm_address" {
		t.Fatal(code(r))
	}
}

// The re-check after connect: the address the connection reached must be the proven one, still in the table with the same MAC
// on the same interface.
func TestRecheck(t *testing.T) {
	h := winHost(t)
	req := guestReq("10.77.0.11", 0)
	p, r := AuthorizeGuest(context.Background(), h, req, true)
	if r != nil {
		t.Fatal(r.Code)
	}
	ok := netip.MustParseAddr("10.77.0.11")
	if r := Recheck(context.Background(), h, p, ok); r != nil {
		t.Fatal(r.Code)
	}
	for _, remote := range []string{"10.77.0.12", "::ffff:10.77.0.11", "127.0.0.1"} {
		if code(Recheck(context.Background(), h, p, netip.MustParseAddr(remote))) != "target_changed" {
			t.Errorf("remote %s", remote)
		}
	}
	change := map[string]func(s *Snapshot){
		"MAC changed": func(s *Snapshot) {
			s.Neighbors = withNeighbor(s.Neighbors, ok, func(n *Neighbor) { n.MAC = "aabbccddeeff" })
		},
		"entry gone":  func(s *Snapshot) { s.Neighbors = nil },
		"unreachable": func(s *Snapshot) { s.Neighbors = withNeighbor(s.Neighbors, ok, func(n *Neighbor) { n.State = 0 }) },
		"other if": func(s *Snapshot) {
			s.Neighbors = withNeighbor(s.Neighbors, ok, func(n *Neighbor) { n.IfIndex = lanIf })
		},
		"zero MAC": func(s *Snapshot) {
			s.Neighbors = withNeighbor(s.Neighbors, ok, func(n *Neighbor) { n.MAC = "000000000000" })
		},
		"incomplete": func(s *Snapshot) { s.Neighbors = withNeighbor(s.Neighbors, ok, func(n *Neighbor) { n.State = 1 }) },
	}
	for name, f := range change {
		h := winHost(t)
		f(&h.snap)
		if code(Recheck(context.Background(), h, p, ok)) != "target_changed" {
			t.Errorf("%s", name)
		}
	}
	h = winHost(t)
	h.err = errors.New("boom")
	if code(Recheck(context.Background(), h, p, ok)) != "target_changed" {
		t.Error("a failed read")
	}
}

func withNeighbor(ns []Neighbor, a netip.Addr, f func(*Neighbor)) []Neighbor {
	out := append([]Neighbor(nil), ns...)
	for i := range out {
		if out[i].Addr == a {
			f(&out[i])
		}
	}
	return out
}

// Every refusal has a sentence, so the console never shows a bare code.
func TestRefusalMessages(t *testing.T) {
	for _, c := range []string{"target_not_vm_address", "address_unknown", "no_host_path", "target_changed", "not_rdp", "pcb_mismatch",
		"relay_limit", "agent_lost", "vm_not_running", "not_found", "shielded_vm", "bad_params", "other"} {
		if (&Refusal{Code: c}).Message() == "" {
			t.Errorf("%s", c)
		}
	}
}

func FuzzParseGuestAddress(f *testing.F) {
	for _, s := range []string{"10.77.0.11", "::1", "::ffff:1.2.3.4", "fe80::1%12", "127.0.0.1", "a", "1.2.3.4.5", "[::1]"} {
		f.Add(s)
	}
	f.Fuzz(func(t *testing.T, s string) {
		a, r := ParseGuestAddress(s)
		if r != nil {
			return
		}
		b := a.WithZone("")
		if a.Is4In6() || b.IsLoopback() || b.IsUnspecified() || b.IsMulticast() || b.Is4() && b.As4()[0] == 0 {
			t.Fatalf("accepted %q", s)
		}
		if a.String() != s && a.Zone() == "" && b.String() != s {
			// the canonical spelling is what is dialed; a non-canonical literal is still a literal
			_ = a
		}
		for _, d := range alwaysDenied {
			if b == d {
				t.Fatalf("accepted %q", s)
			}
		}
	})
}
