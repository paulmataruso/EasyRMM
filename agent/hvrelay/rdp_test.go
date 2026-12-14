package hvrelay

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

type fakeRDP struct {
	st  RDPState
	err error
}

func (f *fakeRDP) Read() (RDPState, error) { return f.st, f.err }

func devEnv(t *testing.T, st RDPState, err error) *env {
	t.Helper()
	return winEnv(t, func(c *Config) { c.RDP = &fakeRDP{st: st, err: err} })
}

func devParams() hvaccess.RelayOpenParams {
	return hvaccess.RelayOpenParams{Kind: hvaccess.KindDeviceRDP, SessionID: sid,
		StreamURL: "/api/agent/v1/hyperv/relay/" + sid, Token: hvaccess.Secret("tok-SECRET-0123456789")}
}

var tpktHello = []byte{3, 0, 0, 11, 6, 0xe0, 0, 0, 0, 0, 0}

func TestDeviceHappyPath(t *testing.T) {
	e := devEnv(t, RDPState{Port: 3390}, nil)
	res, r := e.m.Open(context.Background(), devParams())
	if r != nil || !res.Ok {
		t.Fatalf("%v %v", res, code(r))
	}
	if d := e.target.dials; len(d) != 1 || d[0] != netip.MustParseAddrPort("127.0.0.1:3390") || e.target.locals[0].IsValid() {
		t.Fatalf("dials %v", d)
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	defer tc.Close()
	e.stream.send(tpktHello[:1]) // held until two bytes can be checked
	e.stream.send(tpktHello[1:])
	if got := readFull(t, tc, len(tpktHello)); !bytes.Equal(got, tpktHello) {
		t.Fatalf("%x", got)
	}
	go func() { _, _ = tc.Write(tpktHello) }()
	m := e.stream.next(t)
	if m.text || !bytes.Equal(m.p, tpktHello) {
		t.Fatalf("%+v", m)
	}
	if !e.m.Close(sid, hvaccess.CloseOperatorEnded) {
		t.Fatal("not open")
	}
	if got := e.stream.waitClosed(t); got != hvaccess.CloseOperatorEnded {
		t.Fatal(got)
	}
	waitCount(t, e.m, 0)
}

func TestDeviceHandlersAndResult(t *testing.T) {
	e := devEnv(t, RDPState{Port: 3390}, nil)
	body, _ := os.ReadFile(filepath.Join("..", "..", "internal", "hvaccess", "testdata", "relay_open_device_rdp.json"))
	out := e.m.OpenRDPHandler()(context.Background(), body)
	if !strings.HasPrefix(out, agentproto.NativeResultPrefix) || !strings.Contains(out, `"ok":true`) || !strings.Contains(out, `"port":3390`) {
		t.Fatal(out)
	}
	if strings.Contains(out, "golden-test-token") || strings.Contains(e.log.String(), "golden-test-token") {
		t.Fatal("the token leaked")
	}
	expectReady(t, e.stream)
	c := e.m.CloseRDPHandler()
	if out := c(context.Background(), []byte(`{"sessionId":"11111111-2222-4333-8444-555555555555"}`)); !strings.Contains(out, `"ok":true`) {
		t.Fatal(out)
	}
	e.stream.waitClosed(t)
	waitCount(t, e.m, 0)
	for _, bad := range []string{`{}`, `not json`, `{"sessionId":"x"}`, `{"sessionId":"` + sid + `","x":1}`} {
		if out := c(context.Background(), []byte(bad)); !strings.Contains(out, `"bad_params"`) {
			t.Errorf("%s: %s", bad, out)
		}
	}
}

// Rdp_relay_close ends only device RDP relays: a console's session is not reachable through it.
func TestRDPCloseLeavesOtherKinds(t *testing.T) {
	e := winEnv(t, func(c *Config) { c.RDP = &fakeRDP{st: RDPState{Port: 3390}} })
	if res, r := e.open(params("console", winVM, "", 0)); r != nil || !res.Ok {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	if out := e.m.CloseRDPHandler()(context.Background(), []byte(`{"sessionId":"`+sid+`"}`)); !strings.Contains(out, `"ok":true`) {
		t.Fatal(out)
	}
	time.Sleep(50 * time.Millisecond)
	if e.m.Count() != 1 {
		t.Fatal("the console relay was ended through the device action")
	}
}

// Nothing but the loopback address and the registry's port is ever dialed, and every named target is refused before a dial.
func TestDeviceRefusesAnyOtherTarget(t *testing.T) {
	e := devEnv(t, RDPState{Port: 3389}, nil)
	h := e.m.OpenRDPHandler()
	for name, extra := range map[string]string{
		"port":    `"port":22`,
		"address": `"address":"10.0.0.5"`,
		"vm":      `"vmId":"` + winVM + `"`,
		"kind":    `"kind":"guest_rdp"`,
		"host":    `"host":"evil.example"`,
	} {
		body := `{"sessionId":"` + sid + `","streamUrl":"/api/agent/v1/hyperv/relay/` + sid + `","token":"t",` + extra + `}`
		if out := h(context.Background(), []byte(body)); !strings.Contains(out, `"bad_params"`) {
			t.Errorf("%s: %s", name, out)
		}
	}
	// The validate branch, below the handler's strict decoding.
	for name, mod := range map[string]func(*hvaccess.RelayOpenParams){
		"vm":      func(p *hvaccess.RelayOpenParams) { p.VMID = winVM },
		"address": func(p *hvaccess.RelayOpenParams) { p.Address = "127.0.0.1" },
		"port":    func(p *hvaccess.RelayOpenParams) { p.Port = 22 },
		"session": func(p *hvaccess.RelayOpenParams) { p.SessionID = "x" },
		"token":   func(p *hvaccess.RelayOpenParams) { p.Token = nil },
		"stream":  func(p *hvaccess.RelayOpenParams) { p.StreamURL = "/elsewhere" },
	} {
		p := devParams()
		mod(&p)
		if _, r := e.m.Open(context.Background(), p); r == nil || r.Code != "bad_params" {
			t.Errorf("%s: %v", name, code(r))
		}
	}
	if e.target.dialCount() != 0 || e.dialCount() != 0 {
		t.Fatal("something was dialed")
	}
	// Whatever the registry says, the address is the loopback literal.
	for _, port := range []int{3389, 3390, 40000} {
		e := devEnv(t, RDPState{Port: port}, nil)
		if _, r := e.m.Open(context.Background(), devParams()); r != nil {
			t.Fatal(code(r))
		}
		if d := e.target.dials; len(d) != 1 || d[0].Addr() != netip.MustParseAddr("127.0.0.1") || int(d[0].Port()) != port {
			t.Fatalf("%v", d)
		}
	}
}

func TestDeviceRdpOff(t *testing.T) {
	cases := map[string]struct {
		st  RDPState
		err error
		nil bool
	}{
		"denied":   {st: RDPState{Port: 3389, Denied: true}},
		"error":    {err: errors.New("no key")},
		"port 0":   {st: RDPState{}},
		"too big":  {st: RDPState{Port: 70000}},
		"console":  {st: RDPState{Port: ConsolePort}},
		"no view":  {nil: true},
		"negative": {st: RDPState{Port: -1}},
	}
	for name, c := range cases {
		e := devEnv(t, c.st, c.err)
		if c.nil {
			e = winEnv(t, nil)
		}
		_, r := e.m.Open(context.Background(), devParams())
		if r == nil || r.Code != "rdp_off" {
			t.Errorf("%s: %v", name, code(r))
		}
		if e.target.dialCount() != 0 || e.dialCount() != 0 || e.m.Count() != 0 {
			t.Errorf("%s: dialed or held a slot", name)
		}
	}
	// Nothing listens: the dial fails, the slot is released, no stream is dialed.
	e := devEnv(t, RDPState{Port: 3389}, nil)
	e.target.err = errors.New("refused")
	out := e.m.OpenRDPHandler()(context.Background(), []byte(`{"sessionId":"`+sid+`","streamUrl":"/api/agent/v1/hyperv/relay/`+sid+`","token":"t"}`))
	if !strings.Contains(out, `"rdp_off"`) || !strings.Contains(out, `"ok":false`) {
		t.Fatal(out)
	}
	if e.dialCount() != 0 || e.m.Count() != 0 {
		t.Fatal("slot or stream")
	}
}

func TestDeviceClientFirstBytes(t *testing.T) {
	cases := map[string][]byte{
		"pcb":       pcb(winVM),
		"junk":      []byte("GET / HTTP/1.1\r\n"),
		"version":   {4, 0, 0, 11},
		"reserved":  {3, 1, 0, 11},
		"tls hello": {0x16, 3, 1, 0, 5},
	}
	for name, first := range cases {
		e := devEnv(t, RDPState{Port: 3389}, nil)
		if _, r := e.m.Open(context.Background(), devParams()); r != nil {
			t.Fatal(code(r))
		}
		expectReady(t, e.stream)
		tc := e.target.conn(t)
		e.stream.send(first)
		if got := e.stream.waitClosed(t); got != hvaccess.CloseProtocolViolation {
			t.Errorf("%s: %s", name, got)
		}
		_ = tc.SetReadDeadline(time.Now().Add(time.Second))
		if n, _ := tc.Read(make([]byte, 64)); n != 0 {
			t.Errorf("%s: %d bytes reached the listener", name, n)
		}
		_ = tc.Close()
		waitCount(t, e.m, 0)
	}
}

func TestDeviceTargetFirstBytes(t *testing.T) {
	for name, first := range map[string][]byte{"http": []byte("HTTP/1.1 400"), "one byte": {3}, "ssh": []byte("SSH-2.0-x")} {
		e := devEnv(t, RDPState{Port: 3389}, nil)
		if _, r := e.m.Open(context.Background(), devParams()); r != nil {
			t.Fatal(code(r))
		}
		expectReady(t, e.stream)
		tc := e.target.conn(t)
		go func() { _, _ = tc.Write(first) }()
		if got := e.stream.waitClosed(t); got != hvaccess.CloseNotRDP {
			t.Errorf("%s: %s", name, got)
		}
		for {
			select {
			case m := <-e.stream.out:
				if !m.text {
					t.Errorf("%s: non-RDP bytes were forwarded", name)
				}
				continue
			default:
			}
			break
		}
		_ = tc.Close()
		waitCount(t, e.m, 0)
	}
}

// A frame to the stream never exceeds the gateway's data packet (65,535 bytes), however much the listener writes at once.
func TestDeviceFramesWithinLimit(t *testing.T) {
	e := devEnv(t, RDPState{Port: 3389}, nil)
	if _, r := e.m.Open(context.Background(), devParams()); r != nil {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	tc := e.target.conn(t)
	defer tc.Close()
	payload := append([]byte{3, 0}, bytes.Repeat([]byte{7}, 200000-2)...)
	go func() { _, _ = tc.Write(payload) }()
	var got []byte
	for len(got) < len(payload) {
		m := e.stream.next(t)
		if m.text {
			continue
		}
		if len(m.p) > hvaccess.NativeLimitDataChunkBytes {
			t.Fatalf("a frame of %d bytes", len(m.p))
		}
		got = append(got, m.p...)
	}
	if !bytes.Equal(got, payload) {
		t.Fatal("bytes changed")
	}
}

// Every end path closes both ends and frees the slot.
func TestDeviceEndPaths(t *testing.T) {
	type end struct {
		name string
		do   func(e *env, tc net.Conn)
		want string
	}
	for _, c := range []end{
		{"server close frame", func(e *env, _ net.Conn) { e.stream.in <- msg{true, []byte(`{"t":"close","reason":"client_closed"}`)} }, "client_closed"},
		{"stream error", func(e *env, _ net.Conn) { e.stream.Close("gone") }, hvaccess.CloseAgentStreamClosed},
		{"listener closed", func(_ *env, tc net.Conn) { _ = tc.Close() }, hvaccess.CloseAgentStreamClosed},
		{"manager close", func(e *env, _ net.Conn) { e.m.Close(sid, hvaccess.CloseOperatorEnded) }, hvaccess.CloseOperatorEnded},
	} {
		e := devEnv(t, RDPState{Port: 3389}, nil)
		if _, r := e.m.Open(context.Background(), devParams()); r != nil {
			t.Fatal(code(r))
		}
		expectReady(t, e.stream)
		tc := e.target.conn(t)
		e.stream.send(tpktHello)
		readFull(t, tc, len(tpktHello))
		c.do(e, tc)
		e.stream.waitClosed(t)
		waitCount(t, e.m, 0)
		_ = tc.SetReadDeadline(time.Now().Add(time.Second))
		if _, err := tc.Read(make([]byte, 1)); !errors.Is(err, io.EOF) && !errors.Is(err, io.ErrClosedPipe) {
			t.Errorf("%s: the listener's connection stayed open: %v", c.name, err)
		}
		_ = tc.Close()
	}
	// The setup timeout: a viewer that sends nothing.
	e := winEnv(t, func(c *Config) { c.RDP = &fakeRDP{st: RDPState{Port: 3389}}; c.SetupWait = 100 * time.Millisecond })
	if _, r := e.m.Open(context.Background(), devParams()); r != nil {
		t.Fatal(code(r))
	}
	if got := e.stream.waitClosed(t); got != hvaccess.CloseSetupTimeout {
		t.Fatal(got)
	}
	waitCount(t, e.m, 0)
	// The stream cannot be dialed: no relay is left behind.
	e = devEnv(t, RDPState{Port: 3389}, nil)
	e.m.cfg.Dial = func(context.Context, string, []byte) (Stream, error) { return nil, errors.New("no") }
	if _, r := e.m.Open(context.Background(), devParams()); r == nil || r.Code != "agent_lost" {
		t.Fatal(code(r))
	}
	if e.m.Count() != 0 {
		t.Fatal("slot")
	}
}

// With a real listener on the loopback address (the production dial, its socket hook included), a session passes bytes both ways
// and the listener sees the close.
func TestDeviceRealLoopbackListener(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skip(err)
	}
	defer ln.Close()
	port := ln.Addr().(*net.TCPAddr).Port
	accepted := make(chan net.Conn, 1)
	go func() {
		c, err := ln.Accept()
		if err == nil {
			accepted <- c
		}
	}()
	e := winEnv(t, func(c *Config) { c.RDP = &fakeRDP{st: RDPState{Port: port}}; c.DialTarget = nil })
	e.m.cfg.DialTarget = dialLiteral
	res, r := e.m.Open(context.Background(), devParams())
	if r != nil || !res.Ok {
		t.Fatal(code(r))
	}
	expectReady(t, e.stream)
	srv := <-accepted
	defer srv.Close()
	// The listener sees the relay's local end as the connection's remote end: that is what the wallpaper matches a session on.
	if eps := e.m.DeviceRDPEndpoints(); len(eps) != 1 || eps[0] != srv.RemoteAddr().(*net.TCPAddr).AddrPort() {
		t.Fatalf("endpoints %v, the listener saw %v", eps, srv.RemoteAddr())
	}
	e.stream.send(tpktHello)
	if got := readFull(t, srv, len(tpktHello)); !bytes.Equal(got, tpktHello) {
		t.Fatalf("%x", got)
	}
	if _, err := srv.Write(tpktHello); err != nil {
		t.Fatal(err)
	}
	if m := e.stream.next(t); m.text || !bytes.Equal(m.p, tpktHello) {
		t.Fatalf("%+v", m)
	}
	e.m.Close(sid, hvaccess.CloseOperatorEnded)
	e.stream.waitClosed(t)
	for i := 0; len(e.m.DeviceRDPEndpoints()) != 0; i++ {
		if i > 200 {
			t.Fatalf("endpoints %v after the relay closed", e.m.DeviceRDPEndpoints())
		}
		time.Sleep(10 * time.Millisecond)
	}
	_ = srv.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := srv.Read(make([]byte, 1)); err == nil {
		t.Fatal("the listener's connection stayed open")
	}
}

// The agent's strict decoder takes the server's golden parameters for both actions, and the result carries the port.
func TestDeviceGoldenAndResultShape(t *testing.T) {
	b, err := os.ReadFile(filepath.Join("..", "..", "internal", "hvaccess", "testdata", "relay_open_device_rdp.json"))
	if err != nil {
		t.Fatal(err)
	}
	var p hvaccess.RDPRelayOpenParams
	if !decode(b, &p) || !streamPath.MatchString(pathOf(p.StreamURL)) {
		t.Fatal("the agent's decoder refuses the golden")
	}
	var m map[string]any
	if json.Unmarshal(b, &m) != nil || len(m) != 3 {
		t.Fatal("the golden must be sessionId, streamUrl and token only")
	}
	if NativeRDPOpen != "remote.rdp_relay_open" || NativeRDPClose != "remote.rdp_relay_close" {
		t.Fatal("action names")
	}
}
