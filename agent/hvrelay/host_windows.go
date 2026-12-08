//go:build windows

package hvrelay

import (
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/hex"
	"errors"
	"io"
	"net/netip"
	"os"
	"os/exec"
	"path/filepath"
	"syscall"
	"time"
	"unicode/utf16"
	"unsafe"

	"github.com/google/uuid"
	"golang.org/x/sys/windows"
)

// WindowsHost reads the real host: Hyper-V's configuration and the host's own network view, through one fixed read-only
// PowerShell script, and asks Windows for an ARP answer through SendARP.
type WindowsHost struct{}

// NewWindowsHost returns the host view of this computer.
func NewWindowsHost() HostView { return WindowsHost{} }

const (
	hostReadTimeout = 40 * time.Second
	hostReadMax     = 8 << 20
)

// Snapshot runs the script for the VM. The ID is parsed as a GUID first and only its canonical form reaches the script's
// environment.
func (WindowsHost) Snapshot(ctx context.Context, vmID string) (Snapshot, error) {
	g, err := uuid.Parse(trimBraces(vmID))
	if err != nil {
		return Snapshot{}, err
	}
	ctx, cancel := context.WithTimeout(ctx, hostReadTimeout)
	defer cancel()
	root := os.Getenv("SystemRoot")
	if root == "" {
		root = `C:\Windows`
	}
	ps := filepath.Join(root, "System32", "WindowsPowerShell", "v1.0", "powershell.exe")
	cmd := exec.CommandContext(ctx, ps, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-EncodedCommand", encodedScript()) //nolint:gosec // fixed binary, fixed arguments
	// The agent's own environment (Hyper-V's cmdlets default to this computer through COMPUTERNAME), the VM's ID, and the one
	// module folder Windows PowerShell ships, so a user or machine PSModulePath cannot put another Hyper-V module first.
	cmd.Env = append(os.Environ(), "EASYRMM_HVRELAY_VMID="+g.String(), "PSModulePath="+filepath.Join(root, `System32\WindowsPowerShell\v1.0\Modules`))
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	var out, errOut bytes.Buffer
	cmd.Stdout = &limitedWriter{w: &out, n: hostReadMax}
	cmd.Stderr = &limitedWriter{w: &errOut, n: 4 << 10}
	if err := cmd.Run(); err != nil {
		return Snapshot{}, errors.New("the host read failed")
	}
	return ParseSnapshot(out.Bytes())
}

// encodedScript is the fixed script as -EncodedCommand takes it (UTF-16LE, base64): no stdin parsing of a multi-line script.
func encodedScript() string { return encodeScript(hostScript) }

func encodeScript(s string) string {
	u := utf16.Encode([]rune(s))
	b := make([]byte, 2*len(u))
	for i, c := range u {
		binary.LittleEndian.PutUint16(b[2*i:], c)
	}
	return base64.StdEncoding.EncodeToString(b)
}

type limitedWriter struct {
	w io.Writer
	n int
}

func (l *limitedWriter) Write(p []byte) (int, error) {
	if len(p) > l.n {
		return 0, errors.New("the host's answer is too large")
	}
	l.n -= len(p)
	return l.w.Write(p)
}

var (
	iphlpapi         = windows.NewLazySystemDLL("iphlpapi.dll")
	getIPNetTable2   = iphlpapi.NewProc("GetIpNetTable2")
	freeMibTableProc = iphlpapi.NewProc("FreeMibTable")
)

// mibIPNetRow2 is MIB_IPNET_ROW2 (88 bytes on both 32 and 64 bits): a SOCKADDR_INET, the interface index and LUID, the hardware
// address, its length, the state (NL_NEIGHBOR_STATE, the same numbers Get-NetNeighbor prints), flags and the reachability time.
type mibIPNetRow2 struct {
	Address      [28]byte
	IfIndex      uint32
	IfLuid       uint64
	MAC          [32]byte
	MACLen       uint32
	State        uint32
	Flags        uint8
	_            [3]byte
	Reachability uint32
}

// Neighbors reads the neighbor table through GetIpNetTable2: one system call, no process.
func (WindowsHost) Neighbors(context.Context) ([]Neighbor, error) {
	var table unsafe.Pointer
	if r, _, _ := getIPNetTable2.Call(0, uintptr(unsafe.Pointer(&table))); r != 0 || table == nil {
		return nil, errors.New("the neighbor table could not be read")
	}
	defer func() { _, _, _ = freeMibTableProc.Call(uintptr(table)) }()
	n := *(*uint32)(table) //nolint:gosec // the system's own table
	rows := unsafe.Slice((*mibIPNetRow2)(unsafe.Add(table, 8)), n)
	out := make([]Neighbor, 0, n)
	for _, r := range rows {
		var a netip.Addr
		switch binary.LittleEndian.Uint16(r.Address[:2]) {
		case 2: // AF_INET
			a = netip.AddrFrom4([4]byte(r.Address[4:8]))
		case 23: // AF_INET6
			a = netip.AddrFrom16([16]byte(r.Address[8:24]))
		default:
			continue
		}
		mac := ""
		if r.MACLen >= 6 && r.MACLen <= 32 {
			mac = normMAC(hex.EncodeToString(r.MAC[:r.MACLen]))
		}
		out = append(out, Neighbor{Addr: a, MAC: mac, IfIndex: int(r.IfIndex), State: int(r.State)})
	}
	return out, nil
}

var sendARP = windows.NewLazySystemDLL("iphlpapi.dll").NewProc("SendARP")

// Resolve sends one ARP request for an IPv4 address from the host's own address src. No connection is made and no payload is
// sent; the entry appears in the neighbor table.
func (WindowsHost) Resolve(ctx context.Context, dest, src netip.Addr) {
	if !dest.Is4() || !src.Is4() {
		return
	}
	d, s := dest.As4(), src.As4()
	done := make(chan struct{})
	go func() {
		defer close(done)
		var mac [2]uint32 // SendARP writes 6 bytes
		n := uint32(6)
		_, _, _ = sendARP.Call(uintptr(binary.LittleEndian.Uint32(d[:])), uintptr(binary.LittleEndian.Uint32(s[:])), //nolint:gosec // network-order words for SendARP
			uintptr(unsafe.Pointer(&mac[0])), uintptr(unsafe.Pointer(&n)))
	}()
	select {
	case <-done:
	case <-ctx.Done():
	case <-time.After(2 * time.Second):
	}
}
