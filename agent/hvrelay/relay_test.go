package hvrelay

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

func winEnv(t *testing.T, mod func(*Config)) *env {
	return newEnv(t, fixture(t, "cim.hv-win-a.running.kvp-ok.json"), mod)
}

func readFull(t testing.TB, c net.Conn, n int) []byte {
	t.Helper()
	b := make([]byte, n)
	_ = c.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := io.ReadFull(c, b); err != nil {
		t.Fatalf("reading %d bytes: %v", n, err)
	}
	return b
}

func expectReady(t testing.TB, s *fakeStream) {
	t.Helper()
	m := s.next(t)
	var f hvaccess.ControlFrame
	if !m.text || json.Unmarshal(m.p, &f) != nil || f.T != hvaccess.ControlReady {
		t.Fatalf("not ready: %+v", m)
	}
}

// A console: the target is fixed at 127.0.0.1:2179, exactly one pre-connection PDU of the VM goes first, and then bytes pass
// both ways. The one-time token reaches the stream dial and is not kept.
func TestConsoleHappyPath(t *testing.T) {
	e := winEnv(t, nil)
	res, r := e.open(params("console", winVM, "", 0))
	if r != nil || !res.Ok {
		t.Fatalf("%v %v", res, code(r))
	}
	if d := e.target.dials; len(d) != 1 || d[0] != netip.MustParseAddrPort("127.0.0.1:2179") || e.target.locals[0].IsValid() {
		t.Fatalf("dials %v locals %v", d, e.target.locals)
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	defer tc.Close()
	// The PDU arrives in two pieces, then more bytes follow in the same message as its end.
	pdu := pcb(strings.ToUpper(winVM))
	e.stream.send(pdu[:5])
	e.stream.send(append(append([]byte(nil), pdu[5:]...), []byte("TLS-HELLO")...))
	got := readFull(t, tc, len(pdu)+9)
	if !bytes.Equal(got[:len(pdu)], pdu) || string(got[len(pdu):]) != "TLS-HELLO" {
		t.Fatalf("%x", got)
	}
	// And back.
	go func() { _, _ = tc.Write([]byte("server-bytes")) }()
	if m := e.stream.next(t); m.text || string(m.p) != "server-bytes" {
		t.Fatalf("%+v", m)
	}
	if e.m.Count() != 1 {
		t.Fatal(e.m.Count())
	}
	e.stream.control("close")
	if got := e.stream.waitClosed(t); got != hvaccess.CloseOperatorEnded {
		t.Fatal(got)
	}
	waitCount(t, e.m, 0)
	mustContain(t, e.log.String(), "hyper-v relay closed")
	mustContain(t, e.log.String(), "bytes_up=")
	if string(e.tokens[0]) != "tok-SECRET-0123456789" || e.dialCount() != 1 {
		t.Fatal("the token did not reach the dial")
	}
}

func waitCount(t testing.TB, m *Manager, want int) {
	t.Helper()
	for i := 0; i < 300; i++ {
		if m.Count() == want {
			return
		}
		time.Sleep(10 * time.Millisecond)
	}
	t.Fatalf("relays %d, want %d", m.Count(), want)
}

// Nobody can name a console's target: an address or a port in the job is refused before anything is dialed, and a console
// never connects anywhere but loopback 2179.
func TestConsoleTargetIsFixed(t *testing.T) {
	for _, p := range []hvaccess.RelayOpenParams{params("console", winVM, "10.77.0.11", 0), params("console", winVM, "", 3389), params("console", winVM, "127.0.0.1", 2179)} {
		e := winEnv(t, nil)
		if _, r := e.open(p); code(r) != "bad_params" {
			t.Errorf("%v: %q", p.Address, code(r))
		}
		if e.target.dialCount() != 0 || e.dialCount() != 0 {
			t.Error("dialed")
		}
	}
	for _, st := range []string{"Off", "Saved"} {
		e := winEnv(t, nil)
		e.host.snap.VM.State = st
		if _, r := e.open(params("console", winVM, "", 0)); code(r) != "vm_not_running" || e.target.dialCount() != 0 {
			t.Errorf("%s: %q", st, code(r))
		}
	}
	// A paused VM is admitted: its console shows a frozen screen (the spike, S-A1, and the contract's accepted states).
	paused := winEnv(t, nil)
	paused.host.snap.VM.State = "Paused"
	if _, r := paused.open(params("console", winVM, "", 0)); code(r) == "vm_not_running" {
		t.Error("a paused VM was refused")
	}
	e := winEnv(t, nil)
	e.host.snap.VM.Shielded = true
	if _, r := e.open(params("console", winVM, "", 0)); code(r) != "shielded_vm" {
		t.Fatal(code(r))
	}
	e = winEnv(t, nil)
	if _, r := e.open(params("console", "bd4adb1b-3664-40c3-9725-ee3a5e542051", "", 0)); code(r) != "not_found" {
		t.Fatal(code(r))
	}
}

// The one-PCB rule and the exact parser: another VM's GUID, a name, a version-1 PDU, garbage, an oversize size field and a
// string with text after the GUID all close the relay with pcb_mismatch and send nothing to the target.
func TestConsolePCBRules(t *testing.T) {
	bad := map[string][]byte{
		"other VM":    pcb(linVM),
		"name":        pcb("hv-win-a"),
		"trailing":    pcb(winVM + ";EnhancedMode=1"), // the enhanced option is not built
		"garbage":     bytes.Repeat([]byte{0xff}, 40),
		"tpkt":        {3, 0, 0, 11, 6, 0xe0, 0, 0, 0, 0, 0},
		"size 4":      {4, 0, 0, 0},
		"oversize":    {0, 1, 1, 0},
		"no hyphens":  pcb(strings.ReplaceAll(winVM, "-", "")),
		"urn":         pcb("urn:uuid:" + winVM),
		"version 1":   func() []byte { b := pcb(winVM); b[8] = 1; return b }(),
		"flags":       func() []byte { b := pcb(winVM); b[4] = 1; return b }(),
		"no NUL":      func() []byte { b := pcb(winVM); b[len(b)-2] = 'x'; return b }(),
		"wide char":   func() []byte { b := pcb(winVM); b[19] = 1; return b }(),
		"empty":       pcb(""),
		"cch too big": func() []byte { b := pcb(winVM); b[16] = 200; return b }(),
	}
	for name, b := range bad {
		e := winEnv(t, nil)
		if _, r := e.open(params("console", winVM, "", 0)); r != nil {
			t.Fatal(code(r))
		}
		expectReady(t, e.stream)
		tc := e.target.conn(t)
		e.stream.send(b)
		if got := e.stream.waitClosed(t); got != hvaccess.ClosePCBMismatch {
			t.Errorf("%s: %q", name, got)
		}
		_ = tc.SetReadDeadline(time.Now().Add(300 * time.Millisecond))
		if n, _ := tc.Read(make([]byte, 16)); n != 0 {
			t.Errorf("%s: %d bytes reached the target", name, n)
		}
		_ = tc.Close()
		waitCount(t, e.m, 0)
	}
	// Braces are accepted (and case does not matter).
	e := winEnv(t, nil)
	if _, r := e.open(params("console", "{"+strings.ToUpper(winVM)+"}", "", 0)); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	pdu := pcb("{" + winVM + "}")
	e.stream.send(pdu)
	if !bytes.Equal(readFull(t, tc, len(pdu)), pdu) {
		t.Fatal("pdu")
	}
}

// Only the first PDU is interpreted: a second PCB-shaped PDU (even one that names another VM) is ordinary bytes after it.
func TestOnePCBOnly(t *testing.T) {
	e := winEnv(t, nil)
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	first, second := pcb(winVM), pcb(linVM)
	e.stream.send(first)
	e.stream.send(second)
	got := readFull(t, tc, len(first)+len(second))
	if !bytes.Equal(got, append(append([]byte(nil), first...), second...)) {
		t.Fatal("the second PDU was interpreted or changed")
	}
	if e.stream.closeReasonNow() != "" {
		t.Fatal("closed")
	}
}

func (s *fakeStream) closeReasonNow() string { return s.closeReason() }

// A guest relay: the proof, the dial bound to the host's address, the re-check, then bytes. The first bytes each way must
// be RDP's TPKT header.
func TestGuestHappyPath(t *testing.T) {
	e := winEnv(t, nil)
	res, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0))
	if r != nil || !res.Ok || res.Address != "10.77.0.11" {
		t.Fatalf("%v %v", res, code(r))
	}
	if e.target.dials[0] != netip.MustParseAddrPort("10.77.0.11:3389") || e.target.locals[0] != netip.MustParseAddr("10.77.0.1") {
		t.Fatalf("%v %v", e.target.dials, e.target.locals)
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	defer tc.Close()
	e.stream.send([]byte{3, 0, 0, 19, 14, 0xe0})
	if got := readFull(t, tc, 6); got[0] != 3 {
		t.Fatal(got)
	}
	go func() { _, _ = tc.Write([]byte{3, 0, 0, 11, 6, 0xd0}) }()
	if m := e.stream.next(t); m.text || m.p[0] != 3 {
		t.Fatal(m)
	}
	// A typed port goes through as typed.
	e2 := winEnv(t, nil)
	if _, r := e2.open(params("guest_rdp", winVM, "10.77.0.11", 13389)); r != nil || e2.target.dials[0].Port() != 13389 {
		t.Fatal(code(r))
	}
}

// The relay's refusals leave nothing behind: no dial to the target for a forged address, no dial to the server, no slot used.
func TestForgedTargetsNeverDial(t *testing.T) {
	for _, addr := range []string{"127.0.0.1", "169.254.169.254", "168.63.129.16", "::ffff:127.0.0.1", "172.16.0.85", "172.16.0.5", "10.77.0.1", "10.77.0.12", "evil.example", "10.77.0.13"} {
		e := winEnv(t, nil)
		if _, r := e.open(params("guest_rdp", winVM, addr, 0)); r == nil {
			t.Errorf("%s accepted", addr)
		}
		if e.target.dialCount() != 0 || e.dialCount() != 0 || e.m.Count() != 0 {
			t.Errorf("%s: dials %d %d, slots %d", addr, e.target.dialCount(), e.dialCount(), e.m.Count())
		}
	}
	e := winEnv(t, nil)
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 2179)); code(r) != "target_not_vm_address" || e.target.dialCount() != 0 {
		t.Fatal(code(r))
	}
	// A guest that reports the host's LAN address: the host's table has the LAN address on the LAN interface, not on the VM's switch.
	e = winEnv(t, nil)
	e.host.snap.Neighbors = append(e.host.snap.Neighbors, Neighbor{Addr: netip.MustParseAddr("172.16.0.5"), MAC: "aabbccddeeff", IfIndex: lanIf, State: 5})
	if _, r := e.open(params("guest_rdp", winVM, "172.16.0.5", 0)); r == nil || e.target.dialCount() != 0 {
		t.Fatal("a LAN machine was accepted")
	}
	// The server's own address, as the agent knows it.
	e = winEnv(t, func(c *Config) {
		c.DenyAddrs = func() []netip.Addr { return []netip.Addr{netip.MustParseAddr("10.77.0.11")} }
	})
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); code(r) != "target_not_vm_address" {
		t.Fatal(code(r))
	}
}

// The address changes between the check and the connect: the connection reached a different address than the proven one, or
// the MAC behind it changed after the connection, so the relay closes before one byte is copied and never dials the server.
func TestChangedBetweenCheckAndConnect(t *testing.T) {
	e := winEnv(t, nil)
	e.target.remote = "10.77.0.12:3389" // the connection really went to another machine
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); code(r) != "target_changed" {
		t.Fatal(code(r))
	}
	if e.dialCount() != 0 || e.m.Count() != 0 {
		t.Fatal("the stream was dialed or the slot kept")
	}
	// The remote address is the same but the MAC behind it changed while connecting (read 1 proves, read 2 re-checks).
	e = winEnv(t, nil)
	e.host.onRead = func(n int, s *Snapshot) {
		if n >= 2 {
			for i := range s.Neighbors {
				if s.Neighbors[i].Addr == netip.MustParseAddr("10.77.0.11") {
					s.Neighbors[i].MAC = "aabbccddeeff"
				}
			}
		}
	}
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); code(r) != "target_changed" {
		t.Fatal(code(r))
	}
	if e.dialCount() != 0 || e.m.Count() != 0 {
		t.Fatal("the stream was dialed or the slot kept")
	}
	// A connection reporting an IPv4-mapped form of the address.
	e = winEnv(t, nil)
	e.target.remote = "[::ffff:10.77.0.11]:3389"
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); code(r) != "target_changed" {
		t.Fatal(code(r))
	}
}

// A target that does not speak RDP: the first bytes from it are not a TPKT header, so the relay closes with not_rdp. The same
// for the viewer's first bytes, so the relay is not a general TCP tunnel.
func TestNotRDP(t *testing.T) {
	e := winEnv(t, nil)
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 22)); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	go func() { _, _ = tc.Write([]byte("SSH-2.0-OpenSSH_9.6\r\n")) }()
	if got := e.stream.waitClosed(t); got != hvaccess.CloseNotRDP {
		t.Fatal(got)
	}
	for _, first := range [][]byte{[]byte("GET / HTTP/1.1\r\n"), []byte("SSH-2.0-x"), {0x16, 3, 1, 0}, {0, 0}} {
		e = winEnv(t, nil)
		if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); r != nil {
			t.Fatal(code(r))
		}
		expectReady(t, e.stream)
		tc = e.target.conn(t)
		e.stream.send(first)
		if got := e.stream.waitClosed(t); got != hvaccess.CloseNotRDP {
			t.Errorf("%q: %q", first, got)
		}
		_ = tc.SetReadDeadline(time.Now().Add(200 * time.Millisecond))
		if n, _ := tc.Read(make([]byte, 8)); n != 0 {
			t.Errorf("%q reached the target", first)
		}
	}
	// A guest may also start with a pre-connection PDU of its own VM.
	e = winEnv(t, nil)
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	tc = e.target.conn(t)
	pdu := pcb(winVM)
	e.stream.send(pdu)
	if !bytes.Equal(readFull(t, tc, len(pdu)), pdu) {
		t.Fatal("pdu")
	}
}

// At most 8 relays; the ninth is refused and takes nothing; a closed relay gives its slot back; the same session cannot be
// opened twice; two opens racing for the last slot cannot both win.
func TestCaps(t *testing.T) {
	e := winEnv(t, nil)
	var streams []*fakeStream
	e.m.cfg.Dial = func(_ context.Context, _ string, _ []byte) (Stream, error) {
		s := newStream()
		streams = append(streams, s)
		return s, nil
	}
	ids := make([]string, 9)
	for i := range ids {
		ids[i] = strings.Replace(sid, "5555", "55"+string(rune('0'+i))+"5", 1)
	}
	for i := 0; i < hvaccess.LimitRelaysPerAgent; i++ {
		p := params("console", winVM, "", 0)
		p.SessionID = ids[i]
		if _, r := e.open(p); r != nil {
			t.Fatalf("%d: %s", i, code(r))
		}
	}
	p := params("console", winVM, "", 0)
	p.SessionID = ids[8]
	dials := e.target.dialCount()
	if _, r := e.open(p); code(r) != "relay_limit" || e.target.dialCount() != dials {
		t.Fatal(code(r))
	}
	p.SessionID = ids[0]
	if _, r := e.open(p); r == nil {
		t.Fatal("duplicate session accepted")
	}
	if !e.m.Close(ids[3], hvaccess.CloseOperatorEnded) {
		t.Fatal("close")
	}
	waitCount(t, e.m, 7)
	p.SessionID = ids[8]
	if _, r := e.open(p); r != nil {
		t.Fatal(code(r))
	}
	if e.m.Close("nope", "x") {
		t.Fatal("closed a relay that is not there")
	}
}

func TestCapRace(t *testing.T) {
	e := winEnv(t, nil)
	e.m.cfg.Dial = func(_ context.Context, _ string, _ []byte) (Stream, error) { return newStream(), nil }
	var wg sync.WaitGroup
	var ok, limited int32
	var mu sync.Mutex
	for i := 0; i < 20; i++ {
		wg.Add(1)
		go func(i int) {
			defer wg.Done()
			p := params("console", winVM, "", 0)
			p.SessionID = strings.Replace(sid, "5555", fmt.Sprintf("7%02x7", i), 1)
			_, r := e.open(p)
			mu.Lock()
			defer mu.Unlock()
			if r == nil {
				ok++
			} else if code(r) == "relay_limit" {
				limited++
			}
		}(i)
	}
	wg.Wait()
	if ok != hvaccess.LimitRelaysPerAgent || limited != 20-ok {
		t.Fatalf("ok %d limited %d", ok, limited)
	}
}

// The server's pings are answered; silence for the watchdog's time closes the relay; a hard maximum ends it; so does a viewer
// that never sends a first byte.
func TestWatchdogAndLifetime(t *testing.T) {
	e := winEnv(t, nil)
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	e.stream.control("ping")
	if m := e.stream.next(t); !m.text || !strings.Contains(string(m.p), `"pong"`) {
		t.Fatal(m)
	}
	e = winEnv(t, func(c *Config) { c.Watchdog = 100 * time.Millisecond })
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	if got := e.stream.waitClosed(t); got != hvaccess.CloseAgentStreamClosed {
		t.Fatal(got)
	}
	e = winEnv(t, func(c *Config) { c.MaxAge = 150 * time.Millisecond })
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	if got := e.stream.waitClosed(t); got != hvaccess.CloseHardTimeout {
		t.Fatal(got)
	}
	e = winEnv(t, func(c *Config) { c.SetupWait = 100 * time.Millisecond })
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	if got := e.stream.waitClosed(t); got != hvaccess.CloseSetupTimeout {
		t.Fatal(got)
	}
}

// When the stream or the target ends, the other side is closed and the slot is freed; the agent's own context ending closes
// every relay.
func TestCloseOnEitherEnd(t *testing.T) {
	e := winEnv(t, nil)
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	_ = tc.Close()
	e.stream.waitClosed(t)
	waitCount(t, e.m, 0)

	e = winEnv(t, nil)
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	tc = e.target.conn(t)
	e.stream.Close("browser_closed")
	_ = tc.SetReadDeadline(time.Now().Add(3 * time.Second))
	if _, err := tc.Read(make([]byte, 1)); err == nil {
		t.Fatal("the target stayed open")
	}
	waitCount(t, e.m, 0)

	ctx, cancel := context.WithCancel(context.Background())
	e = winEnv(t, nil)
	e.m.ctx = ctx
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	cancel()
	e.stream.waitClosed(t)
	waitCount(t, e.m, 0)
}

// Failures on the way in leave no relay: the target does not answer, the stream cannot be dialed, the ready frame cannot be
// written.
func TestOpenFailuresReleaseTheSlot(t *testing.T) {
	e := winEnv(t, nil)
	e.target.err = errors.New("refused")
	if _, r := e.open(params("console", winVM, "", 0)); code(r) != "vm_not_running" || e.m.Count() != 0 {
		t.Fatal(code(r))
	}
	e = winEnv(t, nil)
	e.target.err = errors.New("refused")
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); code(r) != "not_rdp" || e.m.Count() != 0 {
		t.Fatal(code(r))
	}
	e = winEnv(t, nil)
	e.m.cfg.Dial = func(context.Context, string, []byte) (Stream, error) { return nil, errors.New("no") }
	if _, r := e.open(params("console", winVM, "", 0)); code(r) != "agent_lost" || e.m.Count() != 0 {
		t.Fatal(code(r))
	}
	e = winEnv(t, nil)
	e.stream.Close("x")
	if _, r := e.open(params("console", winVM, "", 0)); code(r) != "agent_lost" || e.m.Count() != 0 {
		t.Fatal(code(r))
	}
	e = winEnv(t, nil)
	e.host.err = errors.New("boom")
	if _, r := e.open(params("console", winVM, "", 0)); code(r) != "not_found" {
		t.Fatal(code(r))
	}
}

// Parameter checks: a bad session, VM, token, stream path, kind or port is refused before the host is read.
func TestValidation(t *testing.T) {
	mod := map[string]func(*hvaccess.RelayOpenParams){
		"session":   func(p *hvaccess.RelayOpenParams) { p.SessionID = "x" },
		"vm":        func(p *hvaccess.RelayOpenParams) { p.VMID = "hv-win-a" },
		"token":     func(p *hvaccess.RelayOpenParams) { p.Token = nil },
		"long":      func(p *hvaccess.RelayOpenParams) { p.Token = bytes.Repeat([]byte("a"), 300) },
		"path":      func(p *hvaccess.RelayOpenParams) { p.StreamURL = "wss://evil.example/other" },
		"kind":      func(p *hvaccess.RelayOpenParams) { p.Kind = "tcp" },
		"no addr":   func(p *hvaccess.RelayOpenParams) { p.Kind, p.Address = "guest_rdp", "" },
		"bad port":  func(p *hvaccess.RelayOpenParams) { p.Kind, p.Address, p.Port = "guest_rdp", "10.77.0.11", 99999 },
		"port 2179": func(p *hvaccess.RelayOpenParams) { p.Kind, p.Address, p.Port = "guest_rdp", "10.77.0.11", 2179 },
	}
	for name, f := range mod {
		e := winEnv(t, nil)
		p := params("console", winVM, "", 0)
		f(&p)
		if _, r := e.open(p); r == nil || e.host.readCount() != 0 {
			t.Errorf("%s: accepted or read the host", name)
		}
	}
	// The stream's host is the agent's own configuration: a job's URL host is never used, whatever it says.
	e := winEnv(t, nil)
	p := params("console", winVM, "", 0)
	p.StreamURL = "wss://169.254.169.254/api/agent/v1/hyperv/relay/" + sid
	if _, r := e.open(p); r != nil {
		t.Fatal(code(r))
	}
}

// The native handlers: strict parameters, the result line, and the token zeroed after use.
func TestHandlers(t *testing.T) {
	e := winEnv(t, nil)
	h := e.m.OpenHandler()
	body, _ := json.Marshal(map[string]any{"sessionId": sid, "kind": "console", "vmId": winVM, "streamUrl": "wss://x/api/agent/v1/hyperv/relay/" + sid, "token": "tok-ABCDEF"})
	out := h(context.Background(), body)
	if !strings.HasPrefix(out, agentproto.NativeResultPrefix) || !strings.Contains(out, `"ok":true`) {
		t.Fatal(out)
	}
	if strings.Contains(out, "tok-ABCDEF") || strings.Contains(e.log.String(), "tok-ABCDEF") {
		t.Fatal("the token leaked")
	}
	for _, bad := range []string{`{}`, `{"sessionId":"` + sid + `","kind":"console","vmId":"` + winVM + `","token":"t","extra":1}`, `not json`, `{"a":1} {"b":2}`} {
		if out := h(context.Background(), []byte(bad)); !strings.Contains(out, `"bad_params"`) {
			t.Errorf("%s: %s", bad, out)
		}
	}
	forged, _ := json.Marshal(map[string]any{"sessionId": "22222222-2222-4333-8444-555555555555", "kind": "guest_rdp", "vmId": winVM, "address": "127.0.0.1", "token": "t"})
	if out := h(context.Background(), forged); !strings.Contains(out, `"target_not_vm_address"`) || !strings.Contains(out, `"ok":false`) {
		t.Fatal(out)
	}
	c := e.m.CloseHandler()
	if out := c(context.Background(), []byte(`{"sessionId":"`+sid+`"}`)); !strings.Contains(out, `"ok":true`) {
		t.Fatal(out)
	}
	if out := c(context.Background(), []byte(`{"sessionId":"x"}`)); !strings.Contains(out, `"bad_params"`) {
		t.Fatal(out)
	}
	if out := c(context.Background(), []byte(`{"sessionId":"`+sid+`","x":1}`)); !strings.Contains(out, `"bad_params"`) {
		t.Fatal(out)
	}
	// Close of a relay that is not there is still ok: closing is idempotent.
	if out := c(context.Background(), []byte(`{"sessionId":"33333333-2222-4333-8444-555555555555"}`)); !strings.Contains(out, `"ok":true`) {
		t.Fatal(out)
	}
}

// Secret values are zeroed after the job: the handler wipes the token it decoded.
func TestTokenZeroed(t *testing.T) {
	var p hvaccess.RelayOpenParams
	if !decode([]byte(`{"sessionId":"x","token":"abcdef"}`), &p) {
		t.Fatal("decode")
	}
	tok := p.Token
	p.Token.Zero()
	if !bytes.Equal(tok, make([]byte, 6)) {
		t.Fatal("not zeroed")
	}
}

// No payload, token, address or credential is in any log line: only the session, kind, VM name, reason and byte counts.
func TestNoPayloadInLogs(t *testing.T) {
	e := winEnv(t, nil)
	if _, r := e.open(params("guest_rdp", winVM, "10.77.0.11", 0)); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	const sentinel = "PAYLOAD-SENTINEL-9f3a"
	e.stream.send(append([]byte{3, 0, 0, 40}, sentinel...))
	readFull(t, tc, 4+len(sentinel))
	go func() { _, _ = tc.Write(append([]byte{3, 0, 0, 40}, sentinel...)) }()
	e.stream.next(t)
	e.stream.control("close")
	e.stream.waitClosed(t)
	waitCount(t, e.m, 0)
	time.Sleep(50 * time.Millisecond)
	log := e.log.String()
	for _, secret := range []string{sentinel, "tok-SECRET", "10.77.0.11", "00155d005505", "00-15-5D"} {
		if strings.Contains(log, secret) {
			t.Fatalf("%q in the log:\n%s", secret, log)
		}
	}
	mustContain(t, log, "hyper-v relay opened")
	mustContain(t, log, "reason=operator_ended")
}

// A panic in a relay goroutine is logged as a code only (never its text), ends that relay and frees the slot; the agent lives.
func TestPanicRecovered(t *testing.T) {
	e := winEnv(t, nil)
	e.m.cfg.Dial = func(context.Context, string, []byte) (Stream, error) { return &panicStream{Stream: e.stream}, nil }
	if _, r := e.open(params("console", winVM, "", 0)); r != nil {
		t.Fatal(code(r))
	}
	e.stream.control("ping") // the reply write panics in the stream reader's goroutine
	waitCount(t, e.m, 0)
	time.Sleep(50 * time.Millisecond)
	mustContain(t, e.log.String(), "code=panic")
	if strings.Contains(e.log.String(), "hunter2") {
		t.Fatal("the panic text was logged")
	}
}

// panicStream lets the ready frame through and panics on the next write.
type panicStream struct {
	Stream
	n atomic.Int32
}

func (p *panicStream) Write(ctx context.Context, text bool, b []byte) error {
	if p.n.Add(1) > 1 {
		panic("boom with a secret: hunter2")
	}
	return p.Stream.Write(ctx, text, b)
}

// Data races and goroutine leaks: many relays opened and closed.
func TestChurn(t *testing.T) {
	e := winEnv(t, nil)
	e.m.cfg.Dial = func(context.Context, string, []byte) (Stream, error) { return newStream(), nil }
	for i := 0; i < 50; i++ {
		p := params("console", winVM, "", 0)
		if _, r := e.open(p); r != nil {
			t.Fatal(code(r))
		}
		e.m.Close(sid, hvaccess.CloseOperatorEnded)
		waitCount(t, e.m, 0)
	}
}
