// Package hvrelay is the Hyper-V host agent's end of a console or guest-RDP relay (ADR-0104, plan section 5.2 and 6.2).
//
// The agent always dials out: to the target (loopback port 2179 for a console, one proven address and port of a guest) and
// to the server's stream. It never listens. The server chooses the target; this package proves it again, from Hyper-V's own
// configuration and the host's own network view, and nothing a guest reports authorises an address or a port.
//
// There is no name resolution anywhere in this package (a test fails the build if one appears): the only dial is of a
// literal address and port that already passed the proof.
package hvrelay

import (
	"context"
	"net/netip"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// VM is what Hyper-V's configuration says about one virtual machine.
type VM struct {
	ID       string
	Name     string
	State    string
	Shielded bool
	Adapters []Adapter
}

// Adapter is one of the VM's network adapters: the MAC in use (12 lower-case hex digits, no separators), and the virtual
// switch it is connected to ("" when it is not connected). SwitchType is "external", "internal" or "private".
type Adapter struct {
	MAC        string
	Switch     string
	SwitchType string
}

// HostIf is one of the host's own IP interfaces. Switch is the virtual switch the interface is the host's connection to
// ("" for a physical or other interface). Addrs are the host's own addresses there, with their prefixes.
type HostIf struct {
	Index  int
	Alias  string
	Switch string
	Addrs  []netip.Prefix
}

// Neighbor is one entry of the host's neighbour table (ARP or neighbour discovery). State follows Get-NetNeighbor:
// 0 unreachable, 1 incomplete, 2 probe, 3 delay, 4 stale, 5 reachable, 6 permanent.
type Neighbor struct {
	Addr    netip.Addr
	MAC     string
	IfIndex int
	State   int
}

// Snapshot is one read of the host's view.
type Snapshot struct {
	// VM is nil when no virtual machine with that ID is on this host.
	VM        *VM
	Ifs       []HostIf
	Neighbors []Neighbor
}

// HostView reads the host. Windows reads Hyper-V's CIM classes and the neighbour table; tests use stand-ins built from the
// spike's real captures.
type HostView interface {
	Snapshot(ctx context.Context, vmID string) (Snapshot, error)
	// Neighbors reads the host's neighbour table alone, quickly (no Hyper-V read): the re-check after connect uses it.
	Neighbors(ctx context.Context) ([]Neighbor, error)
	// Resolve asks the host's own network stack to learn the hardware address of an on-link IPv4 address, from the host's own
	// address src on the VM's switch (an ARP request: no connection and no payload). Best effort; the answer is read from the
	// neighbour table.
	Resolve(ctx context.Context, dest, src netip.Addr)
}

// Refusal is a refusal code of the contract with its plain sentence.
type Refusal struct{ Code string }

// Message is the console's sentence for the code.
func (r *Refusal) Message() string {
	if m, ok := hvaccess.Refusals[r.Code]; ok {
		return m
	}
	switch r.Code {
	case "not_found":
		return "The virtual machine was not found on this host."
	case "shielded_vm":
		return "A shielded virtual machine cannot be reached this way."
	case "bad_params":
		return "The action's parameters are not valid."
	}
	return "The host refused the connection."
}

func refuse(code string) *Refusal { return &Refusal{Code: code} }

// Fixed values of the relay.
const (
	ConsoleAddr   = "127.0.0.1"
	ConsolePort   = 2179
	DefaultRDP    = 3389
	maxPortNumber = 65535
)

// Proof is what the host proved about a guest address: whose it is and where it is reached.
type Proof struct {
	Addr netip.Addr // without a zone
	Zone string     // the zone to dial a link-local IPv6 address with, else ""
	If   HostIf
	MAC  string
	// VMName is the VM's name, from Hyper-V's configuration, for the one log line.
	VMName string
	// Source is the host's own address on the interface the proof holds on; the dial binds to it so the connection leaves there.
	Source netip.Addr
}

// Request is what the server asked for, parsed.
type Request struct {
	Kind    string
	VMID    string
	Address string
	Port    int
	// Deny are addresses the relay may never dial besides the host's own: the server's.
	Deny []netip.Addr
}

// alwaysDenied are cloud metadata and platform addresses that no VM on a host owns for this purpose.
var alwaysDenied = []netip.Addr{
	netip.MustParseAddr("169.254.169.254"),
	netip.MustParseAddr("168.63.129.16"),
	netip.MustParseAddr("fd00:ec2::254"),
	netip.MustParseAddr("100.100.100.200"),
}

var deniedPrefixes = []netip.Prefix{
	netip.MustParsePrefix("0.0.0.0/8"),
	netip.MustParsePrefix("127.0.0.0/8"),
	netip.MustParsePrefix("224.0.0.0/4"),
	netip.MustParsePrefix("240.0.0.0/4"), // reserved, and the broadcast address
	netip.MustParsePrefix("::/128"),
	netip.MustParsePrefix("::1/128"),
	netip.MustParsePrefix("ff00::/8"),
	netip.MustParsePrefix("64:ff9b::/96"),  // NAT64
	netip.MustParsePrefix("2002::/16"),     // 6to4
	netip.MustParsePrefix("2001::/32"),     // Teredo
	netip.MustParsePrefix("::ffff:0:0/96"), // IPv4-mapped, in any spelling
	netip.MustParsePrefix("::/96"),         // IPv4-compatible
}

var (
	apipa     = netip.MustParsePrefix("169.254.0.0/16")
	linkLocal = netip.MustParsePrefix("fe80::/10")
)

// ParseGuestAddress parses the literal the server sent and applies the denials that need no host data. It accepts a
// literal address only (no name, no brackets, no port); a zone only on an IPv6 link-local address.
func ParseGuestAddress(s string) (netip.Addr, *Refusal) {
	if s == "" || len(s) > 64 || strings.ContainsAny(s, "[]/ \t") {
		return netip.Addr{}, refuse("target_not_vm_address")
	}
	a, err := netip.ParseAddr(s)
	if err != nil {
		return netip.Addr{}, refuse("target_not_vm_address")
	}
	// An IPv4-mapped IPv6 address is refused as written, not unmapped: the relay dials what it proved, in the form it proved.
	if a.Is4In6() {
		return netip.Addr{}, refuse("target_not_vm_address")
	}
	if a.Zone() != "" && !(a.Is6() && linkLocal.Contains(a.WithZone(""))) {
		return netip.Addr{}, refuse("target_not_vm_address")
	}
	bare := a.WithZone("")
	for _, p := range deniedPrefixes {
		if p.Contains(bare) {
			return netip.Addr{}, refuse("target_not_vm_address")
		}
	}
	for _, d := range alwaysDenied {
		if d == bare {
			return netip.Addr{}, refuse("target_not_vm_address")
		}
	}
	if bare.IsLoopback() || bare.IsUnspecified() || bare.IsMulticast() || bare.IsInterfaceLocalMulticast() {
		return netip.Addr{}, refuse("target_not_vm_address")
	}
	if a.Is6() && linkLocal.Contains(bare) && a.Zone() == "" {
		return netip.Addr{}, refuse("target_not_vm_address") // a link-local address means nothing without its interface
	}
	return a, nil
}

// ValidPort is 3389 or a port the operator typed: never 0 and never the console's own port.
func ValidPort(p int) bool { return p >= 1 && p <= maxPortNumber && p != ConsolePort }

// vmChecks is rule 1: the VM exists on this host, is running and is not shielded.
func vmChecks(snap Snapshot, vmID string) (*VM, *Refusal) {
	if snap.VM == nil || !sameGUID(snap.VM.ID, vmID) {
		return nil, refuse("not_found")
	}
	if snap.VM.Shielded {
		return nil, refuse("shielded_vm")
	}
	if !hvaccess.VMStateOK(snap.VM.State) {
		return nil, refuse("vm_not_running")
	}
	return snap.VM, nil
}

// CheckConsole is the console's rule: the VM is there and in an accepted state. The target is fixed; the relay never takes an
// address from anyone.
func CheckConsole(snap Snapshot, vmID string) *Refusal {
	_, r := vmChecks(snap, vmID)
	return r
}

func macValid(state int) bool { return state >= 2 && state <= 6 }

// ownAddress says an address is one the host itself holds on any interface.
func ownAddress(ifs []HostIf, a netip.Addr) bool {
	for _, i := range ifs {
		for _, p := range i.Addrs {
			if p.Addr() == a {
				return true
			}
		}
	}
	return false
}

// AuthorizeGuest is rules 1, 2 and 4 to 6 of the plan's section 5.2 for a guest address: the VM is there and running, the
// address is a literal that is not on the denial list and not the host's or the server's, the host has an interface on the VM's
// switch, that interface is on the address's link, and the neighbour table there holds the address with the MAC of one of the
// VM's adapters on that switch. With resolve true, one ARP request is made when the table has no usable entry.
func AuthorizeGuest(ctx context.Context, h HostView, req Request, resolve bool) (Proof, *Refusal) {
	// What needs no read of the host is refused first: a port, then the address's own form.
	if req.Port == 0 {
		req.Port = DefaultRDP
	}
	if !ValidPort(req.Port) {
		return Proof{}, refuse("target_not_vm_address")
	}
	addr, r := ParseGuestAddress(req.Address)
	if r != nil {
		return Proof{}, r
	}
	snap, err := h.Snapshot(ctx, req.VMID)
	if err != nil {
		return Proof{}, refuse("address_unknown")
	}
	vm, r := vmChecks(snap, req.VMID)
	if r != nil {
		return Proof{}, r
	}
	bare := addr.WithZone("")
	if ownAddress(snap.Ifs, bare) {
		return Proof{}, refuse("target_not_vm_address")
	}
	for _, d := range req.Deny {
		if d.Unmap().WithZone("") == bare {
			return Proof{}, refuse("target_not_vm_address")
		}
	}
	p, r := prove(snap, vm, bare, addr.Zone())
	if r == nil {
		return p, nil
	}
	if r.Code != "address_unknown" || !resolve || !bare.Is4() {
		return Proof{}, r
	}
	// One ARP request on the interface that would hold the proof, then read the table again.
	for _, c := range candidates(snap, vm) {
		if src := sourceFor(c.If, bare); onLink(c.If, bare) && src.IsValid() {
			h.Resolve(ctx, bare, src)
		}
	}
	snap2, err := h.Snapshot(ctx, req.VMID)
	if err != nil {
		return Proof{}, refuse("address_unknown")
	}
	vm2, r := vmChecks(snap2, req.VMID)
	if r != nil {
		return Proof{}, r
	}
	p, r = prove(snap2, vm2, bare, addr.Zone())
	if r != nil {
		return Proof{}, r
	}
	return p, nil
}

type candidate struct {
	If  HostIf
	MAC string
}

// candidates are the (host interface, VM adapter MAC) pairs on the VM's switches. A private switch or an unconnected adapter
// has none.
func candidates(snap Snapshot, vm *VM) []candidate {
	var out []candidate
	for _, a := range vm.Adapters {
		if a.Switch == "" || a.MAC == "" || strings.EqualFold(a.SwitchType, "private") {
			continue
		}
		for _, i := range snap.Ifs {
			if i.Switch != "" && strings.EqualFold(i.Switch, a.Switch) {
				out = append(out, candidate{If: i, MAC: normMAC(a.MAC)})
			}
		}
	}
	return out
}

func onLink(i HostIf, a netip.Addr) bool {
	if a.Is6() && linkLocal.Contains(a) {
		return true
	}
	for _, p := range i.Addrs {
		if p.Contains(a) && !(p.Addr().Is6() && linkLocal.Contains(p.Addr())) {
			return true
		}
	}
	return false
}

func prove(snap Snapshot, vm *VM, addr netip.Addr, zone string) (Proof, *Refusal) {
	cands := candidates(snap, vm)
	if len(cands) == 0 {
		return Proof{}, refuse("no_host_path")
	}
	wrongMAC := false
	badZone := false
	for _, c := range cands {
		if !onLink(c.If, addr) {
			continue
		}
		for _, n := range snap.Neighbors {
			if n.IfIndex != c.If.Index || n.Addr.WithZone("") != addr || !macValid(n.State) {
				continue
			}
			if normMAC(n.MAC) != c.MAC {
				wrongMAC = true
				continue
			}
			p := Proof{Addr: addr, If: c.If, MAC: c.MAC, VMName: vm.Name}
			if apipa.Contains(addr) && !holdsAPIPA(c.If) {
				continue // a link-local IPv4 address only where the host's own vNIC is on that link too
			}
			if addr.Is6() && linkLocal.Contains(addr) {
				if zone == "" || (zone != c.If.Alias && zone != strconv.Itoa(c.If.Index)) {
					badZone = true
					continue
				}
				p.Zone = zone
			} else if zone != "" {
				badZone = true
				continue
			}
			p.Source = sourceFor(c.If, addr)
			if !p.Source.IsValid() {
				continue
			}
			return p, nil
		}
	}
	if wrongMAC || badZone {
		return Proof{}, refuse("target_not_vm_address")
	}
	for _, c := range cands {
		if onLink(c.If, addr) {
			return Proof{}, refuse("address_unknown")
		}
	}
	return Proof{}, refuse("target_not_vm_address")
}

func holdsAPIPA(i HostIf) bool {
	for _, p := range i.Addrs {
		if apipa.Contains(p.Addr()) {
			return true
		}
	}
	return false
}

// sourceFor picks the host's own address on the interface from which the target is on-link, for the dial to bind to.
func sourceFor(i HostIf, target netip.Addr) netip.Addr {
	for _, p := range i.Addrs {
		a := p.Addr()
		if a.Is4() != target.Is4() {
			continue
		}
		if target.Is6() && linkLocal.Contains(target) {
			if linkLocal.Contains(a) {
				return a
			}
			continue
		}
		if p.Contains(target) {
			return a
		}
	}
	return netip.Addr{}
}

// Recheck is rule 3: after connect() and before the first byte is copied, the neighbour entry for the address the connection
// really reached is read again (the host's table only: no ARP request, no PowerShell), and its interface and MAC must be the ones
// the proof held on.
func Recheck(ctx context.Context, h HostView, was Proof, remote netip.Addr) *Refusal {
	if remote.Is4In6() || remote.WithZone("") != was.Addr {
		return refuse("target_changed")
	}
	ns, err := h.Neighbors(ctx)
	if err != nil {
		return refuse("target_changed")
	}
	for _, n := range ns {
		if n.IfIndex == was.If.Index && n.Addr.WithZone("") == was.Addr && macValid(n.State) && normMAC(n.MAC) == was.MAC {
			return nil
		}
	}
	return refuse("target_changed")
}

func normMAC(s string) string {
	var b strings.Builder
	for _, c := range strings.ToLower(s) {
		if (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') {
			b.WriteRune(c)
		}
	}
	return b.String()
}

func sameGUID(a, b string) bool {
	return strings.EqualFold(strings.Trim(a, "{}"), strings.Trim(b, "{}"))
}
