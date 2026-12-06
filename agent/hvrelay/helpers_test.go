package hvrelay

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The spike's real captures of the test host (testdata/spike/fixtures): Hyper-V's own answers for hv-win-a and hv-lin-a.
// What the spike did not capture (the host's interface list) is written here from the same host's recorded facts: the
// host vNIC on EasyRMM-Test-Internal holds 10.77.0.1/24, and the host's LAN address is 172.16.0.85.
const (
	winVM     = "8cbfa836-9d48-45a7-a280-dac6cfffcba2"
	linVM     = "bd4adb1b-3664-40c3-9725-ee3a5e542051"
	vSwitchIf = 12
	lanIf     = 5
	vAlias    = "vEthernet (EasyRMM-Test-Internal)"
)

type capture struct {
	VM struct {
		ID    string `json:"id"`
		Name  string `json:"name"`
		State string `json:"state"`
	} `json:"vm"`
	NICs []struct {
		MacAddress string `json:"MacAddress"`
		SwitchName string `json:"SwitchName"`
	} `json:"getVMNetworkAdapter"`
	Neighbours []struct {
		IPAddress        string `json:"IPAddress"`
		LinkLayerAddress string `json:"LinkLayerAddress"`
		State            int    `json:"State"`
		InterfaceAlias   string `json:"InterfaceAlias"`
	} `json:"neighbourTable"`
}

func fixture(t testing.TB, name string) Snapshot {
	t.Helper()
	b, err := os.ReadFile(filepath.Join("..", "..", "testdata", "spike", "fixtures", name))
	if err != nil {
		t.Fatal(err)
	}
	var c capture
	if err := json.Unmarshal(bytes.TrimPrefix(b, []byte("\xef\xbb\xbf")), &c); err != nil {
		t.Fatal(err)
	}
	s := Snapshot{VM: &VM{ID: c.VM.ID, Name: c.VM.Name, State: c.VM.State}}
	for _, n := range c.NICs {
		s.VM.Adapters = append(s.VM.Adapters, Adapter{MAC: normMAC(n.MacAddress), Switch: n.SwitchName, SwitchType: "internal"})
	}
	for _, n := range c.Neighbours {
		a, err := netip.ParseAddr(n.IPAddress)
		if err != nil || n.InterfaceAlias != vAlias {
			continue
		}
		s.Neighbors = append(s.Neighbors, Neighbor{Addr: a, MAC: normMAC(n.LinkLayerAddress), IfIndex: vSwitchIf, State: n.State})
	}
	s.Ifs = []HostIf{
		{Index: vSwitchIf, Alias: vAlias, Switch: "EasyRMM-Test-Internal", Addrs: []netip.Prefix{netip.MustParsePrefix("10.77.0.1/24"), netip.MustParsePrefix("fe80::1:2:3:4/64")}},
		{Index: lanIf, Alias: "Ethernet", Addrs: []netip.Prefix{netip.MustParsePrefix("172.16.0.85/24")}},
		{Index: 1, Alias: "Loopback Pseudo-Interface 1", Addrs: []netip.Prefix{netip.MustParsePrefix("127.0.0.1/8")}},
	}
	return s
}

// fakeHost is a HostView over a snapshot a test can change between reads.
type fakeHost struct {
	mu       sync.Mutex
	snap     Snapshot
	reads    int
	resolved []netip.Addr
	sources  []netip.Addr
	// onRead runs before read number n (1-based) and may change the snapshot.
	onRead func(n int, s *Snapshot)
	// afterResolve is added to the neighbour table when Resolve is called.
	afterResolve *Neighbor
	err          error
}

func (f *fakeHost) Snapshot(_ context.Context, _ string) (Snapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.reads++
	if f.err != nil {
		return Snapshot{}, f.err
	}
	if f.onRead != nil {
		f.onRead(f.reads, &f.snap)
	}
	s := f.snap
	s.Neighbors = append([]Neighbor(nil), f.snap.Neighbors...)
	return s, nil
}

// Neighbors is the quick read of the table alone; it counts as a read like Snapshot does.
func (f *fakeHost) Neighbors(_ context.Context) ([]Neighbor, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.reads++
	if f.err != nil {
		return nil, f.err
	}
	if f.onRead != nil {
		f.onRead(f.reads, &f.snap)
	}
	return append([]Neighbor(nil), f.snap.Neighbors...), nil
}

func (f *fakeHost) Resolve(_ context.Context, dest, src netip.Addr) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.resolved = append(f.resolved, dest)
	f.sources = append(f.sources, src)
	if f.afterResolve != nil {
		f.snap.Neighbors = append(f.snap.Neighbors, *f.afterResolve)
	}
}

func (f *fakeHost) readCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return f.reads
}

type addrConn struct {
	net.Conn
	remote net.Addr
}

func (c addrConn) RemoteAddr() net.Addr { return c.remote }

func tcpAddr(s string) *net.TCPAddr {
	ap := netip.MustParseAddrPort(s)
	return net.TCPAddrFromAddrPort(ap)
}

// fakeTarget stands in for the console service or a guest's RDP server: dials land here.
type fakeTarget struct {
	mu     sync.Mutex
	dials  []netip.AddrPort
	locals []netip.Addr
	zones  []string
	remote string // the address the connection reports as its remote end ("" = the one dialled)
	err    error
	conns  chan net.Conn
}

func newTarget() *fakeTarget { return &fakeTarget{conns: make(chan net.Conn, 256)} }

func (f *fakeTarget) dial(_ context.Context, local netip.Addr, zone string, to netip.AddrPort) (net.Conn, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.dials = append(f.dials, to)
	f.locals = append(f.locals, local)
	f.zones = append(f.zones, zone)
	if f.err != nil {
		return nil, f.err
	}
	a, b := net.Pipe()
	ra := to.String()
	if f.remote != "" {
		ra = f.remote
	}
	f.conns <- b
	return addrConn{Conn: a, remote: tcpAddr(ra)}, nil
}

func (f *fakeTarget) dialCount() int {
	f.mu.Lock()
	defer f.mu.Unlock()
	return len(f.dials)
}

func (f *fakeTarget) conn(t testing.TB) net.Conn {
	t.Helper()
	select {
	case c := <-f.conns:
		return c
	case <-time.After(3 * time.Second):
		t.Fatal("no connection to the target")
		return nil
	}
}

type msg struct {
	text bool
	p    []byte
}

// fakeStream is the server's end seen from the agent: the test pushes to in and reads from out.
type fakeStream struct {
	in     chan msg
	out    chan msg
	mu     sync.Mutex
	closed bool
	reason string
	done   chan struct{}
}

func newStream() *fakeStream {
	return &fakeStream{in: make(chan msg, 64), out: make(chan msg, 256), done: make(chan struct{})}
}

func (s *fakeStream) Read(ctx context.Context) (bool, []byte, error) {
	select {
	case m := <-s.in:
		return m.text, m.p, nil
	case <-s.done:
		return false, nil, errors.New("closed")
	case <-ctx.Done():
		return false, nil, ctx.Err()
	}
}

func (s *fakeStream) Write(ctx context.Context, text bool, p []byte) error {
	select {
	case <-s.done:
		return errors.New("closed")
	default:
	}
	select {
	case s.out <- msg{text, append([]byte(nil), p...)}:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (s *fakeStream) Close(reason string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.closed {
		return
	}
	s.closed, s.reason = true, reason
	close(s.done)
}

func (s *fakeStream) closeReason() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.reason
}

func (s *fakeStream) send(b []byte)    { s.in <- msg{false, b} }
func (s *fakeStream) control(t string) { s.in <- msg{true, controlFrame(t, "")} }

// waitClosed waits for the agent to close the stream and returns the reason.
func (s *fakeStream) waitClosed(t testing.TB) string {
	t.Helper()
	select {
	case <-s.done:
		return s.closeReason()
	case <-time.After(5 * time.Second):
		t.Fatal("the relay did not close")
		return ""
	}
}

// next returns the next message the agent wrote.
func (s *fakeStream) next(t testing.TB) msg {
	t.Helper()
	select {
	case m := <-s.out:
		return m
	case <-time.After(3 * time.Second):
		t.Fatal("the agent wrote nothing")
		return msg{}
	}
}

// pcb builds the pre-connection PDU of the contract: cbSize, flags 0, version 2, id 0, cchPCB, the string with its NUL.
func pcb(id string) []byte {
	u := utf16.Encode([]rune(id + "\x00"))
	b := make([]byte, 18+2*len(u))
	binary.LittleEndian.PutUint32(b, uint32(len(b)))
	binary.LittleEndian.PutUint32(b[8:], 2)
	binary.LittleEndian.PutUint16(b[16:], uint16(len(u)))
	for i, c := range u {
		binary.LittleEndian.PutUint16(b[18+2*i:], c)
	}
	return b
}

type env struct {
	host   *fakeHost
	target *fakeTarget
	stream *fakeStream
	m      *Manager
	log    *syncBuf
	dials  int
	tokens [][]byte
	mu     sync.Mutex
}

type syncBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuf) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuf) String() string {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.String()
}

func newEnv(t *testing.T, snap Snapshot, mod func(*Config)) *env {
	t.Helper()
	e := &env{host: &fakeHost{snap: snap}, target: newTarget(), stream: newStream(), log: &syncBuf{}}
	ctx, cancel := context.WithCancel(context.Background())
	t.Cleanup(cancel)
	cfg := Config{Host: e.host, DialTarget: e.target.dial, Log: newLogger(e.log), Tick: 20 * time.Millisecond, Watchdog: 5 * time.Second, SetupWait: 5 * time.Second}
	cfg.Dial = func(_ context.Context, session string, token []byte) (Stream, error) {
		e.mu.Lock()
		defer e.mu.Unlock()
		e.dials++
		e.tokens = append(e.tokens, append([]byte(nil), token...))
		return e.stream, nil
	}
	if mod != nil {
		mod(&cfg)
	}
	e.m = NewManager(ctx, cfg)
	return e
}

func (e *env) dialCount() int {
	e.mu.Lock()
	defer e.mu.Unlock()
	return e.dials
}

const sid = "11111111-2222-4333-8444-555555555555"

func params(kind, vm, addr string, port int) hvaccess.RelayOpenParams {
	return hvaccess.RelayOpenParams{SessionID: sid, Kind: kind, VMID: vm, Address: addr, Port: port,
		StreamURL: "wss://rmm.example/api/agent/v1/hyperv/relay/" + sid, Token: hvaccess.Secret("tok-SECRET-0123456789")}
}

func (e *env) open(p hvaccess.RelayOpenParams) (hvaccess.RelayOpenResult, *Refusal) {
	return e.m.Open(context.Background(), p)
}

func mustContain(t testing.TB, s, sub string) {
	t.Helper()
	if !strings.Contains(s, sub) {
		t.Fatalf("%q not in %q", sub, s)
	}
}
