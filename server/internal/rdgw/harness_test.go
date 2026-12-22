package rdgw

import (
	"bytes"
	"context"
	"encoding/binary"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"
	"unicode/utf16"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// testToken is a token in the form EasyRMM makes (the prefix and 43 URL-safe characters).
const testToken = "ergw1_" + "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNO-_"

func init() {
	if len(testToken) != hvaccess.TokenChars {
		panic("testToken has the wrong length")
	}
}

// --- client packet builders (what mstsc sends) ---

func le16(v uint16) []byte { return binary.LittleEndian.AppendUint16(nil, v) }
func le32(v uint32) []byte { return binary.LittleEndian.AppendUint32(nil, v) }

func pkt(typ uint32, body ...[]byte) []byte {
	b := bytes.Join(body, nil)
	h := header(typ, headerLen+len(b))
	copy(h[headerLen:], b)
	return h
}

func u16s(s string) []byte {
	var out []byte
	for _, u := range utf16.Encode([]rune(s)) {
		out = append(out, le16(u)...)
	}
	return out
}

func utf16String(s string, nul bool) []byte {
	b := u16s(s)
	if nul {
		b = append(b, 0, 0)
	}
	return append(le16(uint16(len(b))), b...)
}

func cHandshake(ext uint16) []byte {
	return pkt(hvaccess.PktTypeHandshakeRequest, []byte{1, 0}, le16(0), le16(ext))
}

func cTunnelCreate(caps uint32, fields uint16, cookie []byte) []byte {
	body := [][]byte{le32(caps), le16(fields), le16(0)}
	if fields&uint16(hvaccess.TunnelFieldReauth) != 0 {
		body = append(body, make([]byte, 8))
	}
	if fields&uint16(hvaccess.TunnelFieldPaaCookie) != 0 {
		body = append(body, le16(uint16(len(cookie))), cookie)
	}
	return pkt(hvaccess.PktTypeTunnelCreate, body...)
}

func cookieOf(tok string) []byte { return u16s(tok) }

func cTunnelAuth(name string) []byte {
	n := u16s(name + "\x00")
	return pkt(hvaccess.PktTypeTunnelAuth, le16(0), le16(uint16(len(n))), n)
}

func cChannelCreate(port uint16, names ...string) []byte {
	body := [][]byte{{byte(len(names)), 0}, le16(port), le16(3)}
	for _, n := range names {
		body = append(body, utf16String(n, true))
	}
	return pkt(hvaccess.PktTypeChannelCreate, body...)
}

func cData(p []byte) []byte {
	return pkt(hvaccess.PktTypeData, le16(uint16(len(p))), p)
}

func cKeepalive() []byte     { return pkt(hvaccess.PktTypeKeepalive) }
func cClose() []byte         { return pkt(hvaccess.PktTypeCloseChannel, le32(0)) }
func cCloseResponse() []byte { return pkt(hvaccess.PktTypeCloseChannelResponse, le32(0)) }
func happyOpening(name string) [][]byte {
	return [][]byte{
		cHandshake(uint16(hvaccess.ExtAuthPaa)),
		cTunnelCreate(0x3f, uint16(hvaccess.TunnelFieldPaaCookie), cookieOf(testToken)),
		cTunnelAuth("CLIENT-PC.example.lab"),
		cChannelCreate(3389, name),
	}
}

// --- server packet view ---

type srvPkt struct {
	typ  uint16
	raw  []byte
	body []byte
}

func parseSrv(t testing.TB, b []byte) srvPkt {
	t.Helper()
	if len(b) < headerLen {
		t.Fatalf("server packet of %d bytes", len(b))
	}
	if int(binary.LittleEndian.Uint32(b[4:])) != len(b) {
		t.Fatalf("server packet length field %d, got %d bytes", binary.LittleEndian.Uint32(b[4:]), len(b))
	}
	return srvPkt{typ: binary.LittleEndian.Uint16(b), raw: b, body: b[headerLen:]}
}

func (p srvPkt) u32(off int) uint32 { return binary.LittleEndian.Uint32(p.raw[off:]) }
func (p srvPkt) u16(off int) uint16 { return binary.LittleEndian.Uint16(p.raw[off:]) }

// --- fakes ---

type fakeSession struct {
	id       uuid.UUID
	redir    uint32
	idle     uint32
	authErr  error
	attachFn func(ctx context.Context, name string, port uint16) (Conn, error)

	mu       sync.Mutex
	attached []attachCall
	closed   []closeCall
	closedCh chan struct{}
	watch    chan func(context.Context) bool
}

type attachCall struct {
	Name string
	Port uint16
}

type closeCall struct {
	Reason  string
	In, Out int64
}

func newFakeSession() *fakeSession {
	return &fakeSession{id: uuid.New(), redir: 0x1f, closedCh: make(chan struct{}, 8), watch: make(chan func(context.Context) bool, 1)}
}

// Watch keeps the first tunnel's probe; a session the test's broker hands out again drops the later ones.
func (s *fakeSession) Watch(alive func(context.Context) bool) {
	select {
	case s.watch <- alive:
	default:
	}
}

func (s *fakeSession) ID() uuid.UUID { return s.id }
func (s *fakeSession) Kind() string  { return hvaccess.KindConsole }
func (s *fakeSession) Auth(context.Context) (uint32, uint32, error) {
	return s.redir, s.idle, s.authErr
}

func (s *fakeSession) Attach(ctx context.Context, name string, port uint16) (Conn, error) {
	s.mu.Lock()
	s.attached = append(s.attached, attachCall{name, port})
	s.mu.Unlock()
	return s.attachFn(ctx, name, port)
}

func (s *fakeSession) Close(reason string, in, out int64) {
	s.mu.Lock()
	s.closed = append(s.closed, closeCall{reason, in, out})
	s.mu.Unlock()
	s.closedCh <- struct{}{}
}

func (s *fakeSession) closes() []closeCall {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]closeCall(nil), s.closed...)
}

func (s *fakeSession) waitClosed(t testing.TB) closeCall {
	t.Helper()
	select {
	case <-s.closedCh:
	case <-time.After(5 * time.Second):
		t.Fatal("session was never closed")
	}
	c := s.closes()
	return c[len(c)-1]
}

// pipeConn is the gateway's end of an in-memory pipe; the test holds the relay's end.
type pipeConn struct{ net.Conn }

func (pipeConn) SetWriteDeadline(time.Time) error { return nil }

type fakeBroker struct {
	mu      sync.Mutex
	armed   func(AddrKey) bool
	redeem  func(token string, addr netip.Addr, name string) (Session, error)
	redeems []redeemCall
	armedQ  []AddrKey
}

type redeemCall struct {
	Token string
	Addr  netip.Addr
	Name  string
}

func (b *fakeBroker) Armed(k AddrKey) bool {
	b.mu.Lock()
	b.armedQ = append(b.armedQ, k)
	f := b.armed
	b.mu.Unlock()
	return f == nil || f(k)
}

func (b *fakeBroker) Redeem(_ context.Context, token string, addr netip.Addr, name string) (Session, error) {
	b.mu.Lock()
	b.redeems = append(b.redeems, redeemCall{token, addr, name})
	f := b.redeem
	b.mu.Unlock()
	return f(token, addr, name)
}

func (b *fakeBroker) redeemCount() int {
	b.mu.Lock()
	defer b.mu.Unlock()
	return len(b.redeems)
}

// okBroker redeems any token into the session and relays through a pipe, returning the relay's end by channel.
func okBroker(s *fakeSession) (*fakeBroker, chan net.Conn) {
	relay := make(chan net.Conn, 4)
	s.attachFn = func(context.Context, string, uint16) (Conn, error) {
		a, b := net.Pipe()
		relay <- b
		return pipeConn{a}, nil
	}
	return &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) { return s, nil }}, relay
}

type recObserver struct {
	mu        sync.Mutex
	denied    []string
	lockouts  []AddrKey
	unknown   map[AddrKey]int
	saturated int
}

func newRecObserver() *recObserver { return &recObserver{unknown: map[AddrKey]int{}} }

func (o *recObserver) Denied(_ AddrKey, r string) {
	o.mu.Lock()
	o.denied = append(o.denied, r)
	o.mu.Unlock()
}
func (o *recObserver) Lockout(k AddrKey) {
	o.mu.Lock()
	o.lockouts = append(o.lockouts, k)
	o.mu.Unlock()
}
func (o *recObserver) UnknownTokens(k AddrKey, n int) {
	o.mu.Lock()
	o.unknown[k] += n
	o.mu.Unlock()
}
func (o *recObserver) Saturated() { o.mu.Lock(); o.saturated++; o.mu.Unlock() }
func (o *recObserver) deniedList() []string {
	o.mu.Lock()
	defer o.mu.Unlock()
	return append([]string(nil), o.denied...)
}

// --- the server and a client like mstsc ---

type rdgMethod struct{ base http.RoundTripper }

// RoundTrip changes the method as mstsc does: the upgrade request is RDG_OUT_DATA.
func (m rdgMethod) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	r.Method = hvaccess.GatewayMethod
	return m.base.RoundTrip(r)
}

func newServer(t testing.TB, cfg Config) (*Gateway, *httptest.Server) {
	t.Helper()
	g := New(cfg)
	mux := http.NewServeMux()
	mux.Handle("/", g)
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return g, srv
}

type client struct {
	t   testing.TB
	c   *websocket.Conn
	hdr http.Header // the upgrade response's headers
}

func mstscHeaders() http.Header {
	h := http.Header{}
	h.Set("User-Agent", "MS-RDGateway/1.0")
	h.Set("RDG-Connection-Id", "{5B5D8B4E-646F-4651-9CA5-DBB043864FFC}")
	h.Set("RDG-Auth-Scheme", "PAA")
	h.Set("Pragma", "no-cache")
	return h
}

// dialTo upgrades like mstsc; it returns the client, or the HTTP response if the server did not upgrade.
func dialTo(t testing.TB, srv *httptest.Server, method string) (*client, int, error) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	rt := http.RoundTripper(http.DefaultTransport.(*http.Transport).Clone())
	if method != "" {
		rt = rdgMethod{rt}
	}
	c, resp, err := websocket.Dial(ctx, srv.URL+hvaccess.GatewayPath, &websocket.DialOptions{ //nolint:bodyclose // a WebSocket upgrade response has no body to close
		HTTPClient: &http.Client{Transport: rt}, HTTPHeader: mstscHeaders(), CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		status := 0
		if resp != nil {
			status = resp.StatusCode
		}
		return nil, status, err //nolint:bodyclose // a refused upgrade; the library has consumed it
	}
	c.SetReadLimit(1 << 20)
	cl := &client{t: t, c: c, hdr: resp.Header}
	t.Cleanup(func() { _ = c.CloseNow() })
	return cl, resp.StatusCode, nil
}

func dial(t testing.TB, srv *httptest.Server) *client {
	t.Helper()
	c, status, err := dialTo(t, srv, hvaccess.GatewayMethod)
	if err != nil {
		t.Fatalf("dial: %v (status %d)", err, status)
	}
	return c
}

func (c *client) send(b ...[]byte) {
	c.t.Helper()
	for _, p := range b {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		err := c.c.Write(ctx, websocket.MessageBinary, p)
		cancel()
		if err != nil {
			c.t.Fatalf("send: %v", err)
		}
	}
}

func (c *client) recvErr(d time.Duration) (srvPkt, error) {
	ctx, cancel := context.WithTimeout(context.Background(), d)
	defer cancel()
	typ, b, err := c.c.Read(ctx)
	if err != nil {
		return srvPkt{}, err
	}
	if typ != websocket.MessageBinary {
		c.t.Fatalf("server sent a text message")
	}
	return parseSrv(c.t, b), nil
}

func (c *client) recv() srvPkt {
	c.t.Helper()
	p, err := c.recvErr(5 * time.Second)
	if err != nil {
		c.t.Fatalf("recv: %v", err)
	}
	return p
}

func (c *client) expectType(typ uint32) srvPkt {
	c.t.Helper()
	p := c.recv()
	if uint32(p.typ) != typ {
		c.t.Fatalf("got packet type %#x, want %#x", p.typ, typ)
	}
	return p
}

// expectGone waits for the server to end the connection (any close or error).
func (c *client) expectGone() {
	c.t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		if _, err := c.recvErr(time.Until(deadline)); err != nil {
			return
		}
	}
	c.t.Fatal("the connection stayed open")
}

// open drives a client to the open state and returns the relay's end of the pipe.
func openSession(t testing.TB, c *client, relay chan net.Conn) net.Conn {
	t.Helper()
	pk := happyOpening("target.example")
	c.send(pk[0])
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	c.send(pk[1])
	c.expectType(hvaccess.PktTypeTunnelResponse)
	c.send(pk[2])
	c.expectType(hvaccess.PktTypeTunnelAuthResponse)
	c.send(pk[3])
	r := c.expectType(hvaccess.PktTypeChannelResponse)
	if r.u32(8) != 0 {
		t.Fatalf("channel response error %#x", r.u32(8))
	}
	select {
	case rc := <-relay:
		t.Cleanup(func() { _ = rc.Close() })
		return rc
	case <-time.After(5 * time.Second):
		t.Fatal("Attach never returned a pipe")
		return nil
	}
}

func containsToken(b []byte) bool {
	return bytes.Contains(b, []byte(testToken)) || bytes.Contains(b, u16s(testToken)) ||
		strings.Contains(string(b), testToken[len(hvaccess.TokenPrefix):])
}
