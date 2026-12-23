package rdgw

import (
	"bytes"
	"context"
	"encoding/binary"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

func fastCfg(b Broker) Config {
	return Config{
		Broker: b, UpgradeToToken: 2 * time.Second, ClientLost: 2 * time.Second, WriteDeadline: 2 * time.Second,
		AgentStreamWait: time.Second, CloseGrace: 300 * time.Millisecond,
	}
}

func TestHappyPathAndStreaming(t *testing.T) {
	s := newFakeSession()
	s.idle = 30
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	if c.hdr.Get("Sec-WebSocket-Protocol") != "" || c.hdr.Get("Sec-WebSocket-Extensions") != "" {
		t.Fatalf("subprotocol or extension was negotiated: %v", c.hdr)
	}
	pk := happyOpening("any-name\x00")
	c.send(pk[0])
	hs := c.expectType(hvaccess.PktTypeHandshakeResponse)
	if hs.u32(8) != 0 || hs.u16(16) != uint16(hvaccess.ExtAuthPaa) || hs.raw[12] != 1 || hs.raw[13] != 0 {
		t.Fatalf("handshake response % x", hs.raw)
	}
	c.send(pk[1])
	tr := c.expectType(hvaccess.PktTypeTunnelResponse)
	if tr.u16(14) != 3 || tr.u32(22) != hvaccess.CapIdleTimeout {
		t.Fatalf("tunnel response % x", tr.raw)
	}
	if b.redeemCount() != 0 {
		t.Fatal("the token was spent before tunnel auth")
	}
	c.send(pk[2])
	ar := c.expectType(hvaccess.PktTypeTunnelAuthResponse)
	if ar.u32(8) != 0 || ar.u16(12) != 3 || ar.u32(16) != 0x1f || ar.u32(20) != 30 {
		t.Fatalf("auth response % x", ar.raw)
	}
	if got := b.redeems[0]; got.Token != testToken || got.Name != "CLIENT-PC.example.lab" || got.Addr != netip.MustParseAddr("127.0.0.1") {
		t.Fatalf("redeem call %+v", got)
	}
	c.send(pk[3])
	cr := c.expectType(hvaccess.PktTypeChannelResponse)
	if cr.u32(8) != 0 || cr.u16(12) != 1 || cr.u32(16) != 1 {
		t.Fatalf("channel response % x", cr.raw)
	}
	rc := <-relay

	// Client to target, as one stream: a PCB frame then a TLS hello in the next frame.
	c.send(cData([]byte("PCB-frame")), cData([]byte("ClientHello")))
	got := make([]byte, 9+11)
	if _, err := io.ReadFull(rc, got); err != nil || string(got) != "PCB-frameClientHello" {
		t.Fatalf("relay got %q %v", got, err)
	}
	// Target to client.
	go func() { _, _ = rc.Write([]byte("server-hello")) }()
	d := c.expectType(hvaccess.PktTypeData)
	if string(d.body[2:]) != "server-hello" {
		t.Fatalf("data %q", d.body)
	}
	// Keepalives are accepted in any state and not answered with an error.
	c.send(cKeepalive())
	// A client close: answered, ended as client_closed, counted bytes.
	c.send(cClose())
	cl := c.expectType(hvaccess.PktTypeCloseChannelResponse)
	if len(cl.raw) != 12 || cl.u32(8) != 0 {
		t.Fatalf("close response % x", cl.raw)
	}
	got2 := s.waitClosed(t)
	if got2.Reason != "client_closed" || got2.In != 20 || got2.Out != 12 {
		t.Fatalf("close %+v", got2)
	}
	if n := len(s.closes()); n != 1 {
		t.Fatalf("session closed %d times", n)
	}
	// The names the client sent are passed (cleaned) and nothing else about them is used.
	if len(s.attached) != 1 || s.attached[0] != (attachCall{"any-name", 3389}) {
		t.Fatalf("attach %+v", s.attached)
	}
}

func TestGetMethodIsAcceptedToo(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c, _, err := dialTo(t, srv, "")
	if err != nil {
		t.Fatal(err)
	}
	c.send(cHandshake(2))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
}

func TestNoIdleCapabilityMeansNoIdleField(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	c.send(cHandshake(2), cTunnelCreate(0x0d, 1, cookieOf(testToken)))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	tr := c.expectType(hvaccess.PktTypeTunnelResponse)
	if tr.u32(22) != 0 {
		t.Fatalf("caps % x", tr.raw)
	}
	c.send(cTunnelAuth("pc"))
	ar := c.expectType(hvaccess.PktTypeTunnelAuthResponse)
	if len(ar.raw) != 20 || ar.u16(12) != 1 {
		t.Fatalf("auth response % x", ar.raw)
	}
}

// --- edge: 404 before any upgrade ---

type rawResp struct {
	StatusCode int
	Header     http.Header
	Body       []byte
}

func rawGet(t testing.TB, srv string, mut func(*http.Request)) rawResp {
	t.Helper()
	req, _ := http.NewRequest(http.MethodGet, srv+hvaccess.GatewayPath, nil)
	req.Header.Set("Connection", "Upgrade")
	req.Header.Set("Upgrade", "websocket")
	req.Header.Set("Sec-WebSocket-Version", "13")
	req.Header.Set("Sec-WebSocket-Key", "dGhlIHNhbXBsZSBub25jZQ==")
	if mut != nil {
		mut(req)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	defer resp.Body.Close()
	out := rawResp{StatusCode: resp.StatusCode, Header: resp.Header}
	if resp.StatusCode != http.StatusSwitchingProtocols { // an upgraded body is the connection itself
		out.Body, _ = io.ReadAll(resp.Body)
	}
	return out
}

func TestUnarmedIsA404WithNoUpgrade(t *testing.T) {
	b := &fakeBroker{armed: func(AddrKey) bool { return false }, redeem: func(string, netip.Addr, string) (Session, error) {
		t.Error("Redeem called while unarmed")
		return nil, &Denied{"unarmed"}
	}}
	g, srv := newServer(t, fastCfg(b))
	_, status, err := dialTo(t, srv, hvaccess.GatewayMethod)
	if err == nil || status != 404 {
		t.Fatalf("unarmed: err=%v status=%d", err, status)
	}
	r := rawGet(t, srv.URL, nil)
	if r.StatusCode != 404 || len(r.Body) != 0 || r.Header.Get("Upgrade") != "" {
		t.Fatalf("status %d body %q", r.StatusCode, r.Body)
	}
	if g.Stats().NotFound < 2 {
		t.Fatal("not counted")
	}
}

func TestArmedForOtherKeysOnlyIsA404(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	b.armed = func(k AddrKey) bool { return k == "203.0.113.9" } // same-address rows for another client
	_, srv := newServer(t, fastCfg(b))
	if r := rawGet(t, srv.URL, nil); r.StatusCode != 404 {
		t.Fatalf("status %d", r.StatusCode)
	}
	if len(b.armedQ) != 1 || b.armedQ[0] != "127.0.0.1" {
		t.Fatalf("Armed was asked about %v", b.armedQ)
	}
}

func TestOnlyTheExactRequestIsServed(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	cases := map[string]func(*http.Request){
		"wrong path":       func(r *http.Request) { r.URL.Path = "/remoteDesktopGateway" },
		"path with tail":   func(r *http.Request) { r.URL.Path = hvaccess.GatewayPath + "x" },
		"kdc proxy":        func(r *http.Request) { r.URL.Path = hvaccess.KDCProxyPath },
		"rpc":              func(r *http.Request) { r.URL.Path = "/rpc/rpcproxy.dll" },
		"post":             func(r *http.Request) { r.Method = http.MethodPost },
		"rpc_in_data":      func(r *http.Request) { r.Method = "RPC_IN_DATA" },
		"no upgrade":       func(r *http.Request) { r.Header.Del("Upgrade") },
		"no connection":    func(r *http.Request) { r.Header.Del("Connection") },
		"other upgrade":    func(r *http.Request) { r.Header.Set("Upgrade", "h2c") },
		"version 8":        func(r *http.Request) { r.Header.Set("Sec-WebSocket-Version", "8") },
		"origin present":   func(r *http.Request) { r.Header.Set("Origin", "https://evil.example") },
		"same-site origin": func(r *http.Request) { r.Header.Set("Origin", srv.URL) },
	}
	for name, mut := range cases {
		r := rawGet(t, srv.URL, mut)
		if r.StatusCode != 404 {
			t.Errorf("%s: status %d", name, r.StatusCode)
		}
	}
	if b.redeemCount() != 0 {
		t.Fatal("redeem called")
	}
	for _, p := range []string{hvaccess.KDCProxyPath, "/rpc/rpcproxy.dll", "/rpc/"} {
		if !IsRefusedPath(p) {
			t.Errorf("%s is not a refused path", p)
		}
	}
	if IsRefusedPath("/rpcx") || IsRefusedPath(hvaccess.GatewayPath) || !IsGatewayPath(hvaccess.GatewayPath) || IsGatewayPath("/") {
		t.Error("path predicates")
	}
	if hvaccess.KDCProxyStatus != 404 || hvaccess.RPCStatus != 404 {
		t.Error("the contract's statuses for refused paths are 404")
	}
}

func TestClientAddrHookAndKeys(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	cfg := fastCfg(b)
	cfg.ClientAddr = func(*http.Request) netip.Addr { return netip.MustParseAddr("2001:db8:1:2:aaaa:bbbb:cccc:dddd") }
	_, srv := newServer(t, cfg)
	c := dial(t, srv)
	c.send(cHandshake(2))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	if b.armedQ[0] != "2001:db8:1:2::/64" {
		t.Fatalf("key %q", b.armedQ[0])
	}
	if KeyFor(netip.MustParseAddr("::ffff:192.0.2.7")) != "192.0.2.7" || KeyFor(netip.Addr{}) != "" ||
		KeyFor(netip.MustParseAddr("fe80::1%eth0")) != "fe80::/64" {
		t.Fatal("KeyFor")
	}
	// An address the edge could not name is never armed.
	cfg.ClientAddr = func(*http.Request) netip.Addr { return netip.Addr{} }
	_, srv2 := newServer(t, cfg)
	if r := rawGet(t, srv2.URL, nil); r.StatusCode != 404 {
		t.Fatalf("status %d", r.StatusCode)
	}
	if a := remoteAddr(&http.Request{RemoteAddr: "garbage"}); a.IsValid() {
		t.Fatal("remoteAddr")
	}
}

// --- misuse (RDPGW_PLAN section 12.2, the rows that are the gateway's) ---

func TestMalformedTokensNeverReachTheBroker(t *testing.T) {
	alpha := testToken[len(hvaccess.TokenPrefix):]
	cases := map[string][]byte{
		"too short":   cookieOf(testToken[:30]),
		"too long":    cookieOf(testToken + "xx"),
		"alphabet":    cookieOf("ergw1_" + alpha[:42] + "+"),
		"prefix":      cookieOf("ergw2_" + alpha),
		"odd length":  append(cookieOf(testToken), 0),
		"utf-8 bytes": []byte(testToken),
		"empty":       {},
		"jwe":         cookieOf(strings.Repeat("e", 230)),
	}
	for name, cookie := range cases {
		t.Run(name, func(t *testing.T) {
			b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) {
				t.Error("Redeem called for a malformed token")
				return nil, &Denied{"unknown"}
			}}
			obs := newRecObserver()
			cfg := fastCfg(b)
			cfg.Observer = obs
			g, srv := newServer(t, cfg)
			c := dial(t, srv)
			c.send(cHandshake(2))
			c.expectType(hvaccess.PktTypeHandshakeResponse)
			c.send(cTunnelCreate(0x3f, 1, cookie))
			r := c.expectType(hvaccess.PktTypeTunnelResponse)
			if r.u32(10) != hvaccess.EProxyCookieBadPacket || len(r.raw) != 18 {
				t.Fatalf("response % x", r.raw)
			}
			c.expectGone()
			if got := obs.deniedList(); len(got) != 1 || got[0] != "malformed" {
				t.Fatalf("observer %v", got)
			}
			if g.Stats().Denied != 1 || b.redeemCount() != 0 {
				t.Fatal("counters")
			}
		})
	}
}

func TestTunnelCreateWithoutPAAFlag(t *testing.T) {
	b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) {
		t.Error("Redeem called")
		return nil, &Denied{"unknown"}
	}}
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	c.send(cHandshake(2), cTunnelCreate(0x3f, 0, nil))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	r := c.expectType(hvaccess.PktTypeTunnelResponse)
	if r.u32(10) != hvaccess.EProxyUnsupportedAuthenticationMethod {
		t.Fatalf("response % x", r.raw)
	}
	c.expectGone()
	// Reauth only, still no cookie.
	c = dial(t, srv)
	c.send(cHandshake(2), cTunnelCreate(0, uint16(hvaccess.TunnelFieldReauth), nil))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	if r := c.expectType(hvaccess.PktTypeTunnelResponse); r.u32(10) != hvaccess.EProxyUnsupportedAuthenticationMethod {
		t.Fatalf("response % x", r.raw)
	}
}

func TestHandshakeWithoutPAAOrWithAnotherVersion(t *testing.T) {
	b := &fakeBroker{}
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	c.send(cHandshake(0))
	r := c.expectType(hvaccess.PktTypeHandshakeResponse)
	if r.u32(8) != hvaccess.EProxyUnsupportedAuthenticationMethod {
		t.Fatalf("% x", r.raw)
	}
	c.expectGone()
	c = dial(t, srv)
	h := cHandshake(2)
	h[8] = 2
	c.send(h)
	if r := c.expectType(hvaccess.PktTypeHandshakeResponse); r.u32(8) != hvaccess.EProxyNotSupported {
		t.Fatalf("% x", r.raw)
	}
	c.expectGone()
	// PAA among other methods is answered with PAA only.
	c = dial(t, srv)
	c.send(cHandshake(0x7))
	if r := c.expectType(hvaccess.PktTypeHandshakeResponse); r.u32(8) != 0 || r.u16(16) != 2 {
		t.Fatalf("% x", r.raw)
	}
}

func TestEveryDenialIsRefusedWithItsHRESULTAndNoLeak(t *testing.T) {
	for _, d := range hvaccess.GatewayDenials {
		t.Run(d.Code, func(t *testing.T) {
			b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) { return nil, &Denied{d.Code} }}
			_, srv := newServer(t, fastCfg(b))
			c := dial(t, srv)
			c.send(cHandshake(2), cTunnelCreate(0x3f, 1, cookieOf(testToken)), cTunnelAuth("pc"))
			var all []byte
			for _, typ := range []uint32{hvaccess.PktTypeHandshakeResponse, hvaccess.PktTypeTunnelResponse, hvaccess.PktTypeTunnelAuthResponse} {
				p := c.expectType(typ)
				all = append(all, p.raw...)
				if typ == hvaccess.PktTypeTunnelAuthResponse {
					if p.u32(8) != DenialCode(d.Code) || len(p.raw) != 16 {
						t.Fatalf("auth response % x", p.raw)
					}
				}
			}
			if containsToken(all) {
				t.Fatal("the token is in an answer")
			}
			c.expectGone()
		})
	}
}

func TestBrokerErrorThatIsNotDeniedIsInternal(t *testing.T) {
	b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) { return nil, errors.New("db down: secret-detail") }}
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	c.send(cHandshake(2), cTunnelCreate(0x3f, 1, cookieOf(testToken)), cTunnelAuth("pc"))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	c.expectType(hvaccess.PktTypeTunnelResponse)
	r := c.expectType(hvaccess.PktTypeTunnelAuthResponse)
	if r.u32(8) != hvaccess.EProxyInternalError || bytes.Contains(r.raw, []byte("secret")) {
		t.Fatalf("% x", r.raw)
	}
}

func TestAuthFailureAfterRedeemClosesTheSession(t *testing.T) {
	s := newFakeSession()
	s.authErr = &Denied{"rights_removed"}
	b, _ := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	c.send(cHandshake(2), cTunnelCreate(0x3f, 1, cookieOf(testToken)), cTunnelAuth("pc"))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	c.expectType(hvaccess.PktTypeTunnelResponse)
	r := c.expectType(hvaccess.PktTypeTunnelAuthResponse)
	if r.u32(8) != hvaccess.EProxyRapAccessDenied {
		t.Fatalf("% x", r.raw)
	}
	if got := s.waitClosed(t); got.Reason != "rights_removed" {
		t.Fatalf("close %+v", got)
	}
}

// Two tunnels with one token at once: the broker spends it once; the second connection is denied "used".
func TestTwoTunnelsWithOneTokenAtOnce(t *testing.T) {
	s := newFakeSession()
	_, _ = okBroker(s)
	var used atomic.Bool
	b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) {
		if !used.CompareAndSwap(false, true) {
			return nil, &Denied{"used"}
		}
		return s, nil
	}}
	_, srv := newServer(t, fastCfg(b))
	c1, c2 := dial(t, srv), dial(t, srv)
	var wg sync.WaitGroup
	results := make([]uint32, 2)
	for i, c := range []*client{c1, c2} {
		wg.Add(1)
		go func() {
			defer wg.Done()
			c.send(cHandshake(2), cTunnelCreate(0x3f, 1, cookieOf(testToken)), cTunnelAuth("pc"))
			c.expectType(hvaccess.PktTypeHandshakeResponse)
			c.expectType(hvaccess.PktTypeTunnelResponse)
			results[i] = c.expectType(hvaccess.PktTypeTunnelAuthResponse).u32(8)
		}()
	}
	wg.Wait()
	denied := hvaccess.EProxyCookieAuthenticationAccessDenied
	if (results[0] != 0 || results[1] != denied) && (results[1] != 0 || results[0] != denied) {
		t.Fatalf("results %#x", results)
	}
}

func TestSecondTunnelCreateAfterUseIsRefused(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	for _, state := range []int{2, 3, 4} { // after tunnel create, after auth, after channel create
		c := dial(t, srv)
		pk := happyOpening("t")
		c.send(pk[:state]...)
		for i := 0; i < state; i++ {
			c.recv()
		}
		c.send(pk[1])
		// A violation is answered with a close (a tunnel exists) and then the connection ends.
		gotClose := false
		for {
			p, err := c.recvErr(5 * time.Second)
			if err != nil {
				break
			}
			if uint32(p.typ) == hvaccess.PktTypeCloseChannel {
				gotClose = true
				if p.u32(8) != hvaccess.EProxyNotSupported {
					t.Fatalf("close status %#x", p.u32(8))
				}
			}
		}
		if !gotClose {
			t.Fatalf("state %d: no close before the disconnect", state)
		}
	}
	if n := b.redeemCount(); n != 2 {
		t.Fatalf("Redeem called %d times, want once for each of the two connections that reached tunnel auth", n)
	}
}

func TestOutOfOrderPackets(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	obs := newRecObserver()
	cfg := fastCfg(b)
	cfg.Observer = obs
	cfg.Limits = Limits{Burst: 100, PerKeyPerMinute: 6000}
	g, srv := newServer(t, cfg)
	pk := happyOpening("t")
	cases := map[string][][]byte{
		"tunnel create first":  {pk[1]},
		"tunnel auth first":    {pk[2]},
		"channel create first": {pk[3]},
		"data first":           {cData([]byte("x"))},
		"close response first": {cCloseResponse()},
		"channel before auth":  {pk[0], pk[1], pk[3]},
		"auth before create":   {pk[0], pk[2]},
		"two handshakes":       {pk[0], pk[0]},
		"data before channel":  {pk[0], pk[1], pk[2], cData([]byte("x"))},
		"data after tunnel":    {pk[0], pk[1], cData([]byte("x"))},
		"second tunnel auth":   {pk[0], pk[1], pk[2], pk[2]},
		"close response early": {pk[0], cCloseResponse()},
	}
	for name, seq := range cases {
		t.Run(name, func(t *testing.T) {
			c := dial(t, srv)
			c.send(seq...)
			c.expectGone()
		})
	}
	if g.Stats().Violations < int64(len(cases)) {
		t.Fatalf("violations counted: %d", g.Stats().Violations)
	}
	if n := len(obs.deniedList()); n < len(cases) {
		t.Fatalf("observer saw %d", n)
	}
}

func TestSecondChannelIsRefused(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	openSession(t, c, relay)
	c.send(cChannelCreate(3389, "again"))
	sawClose := false
	for {
		p, err := c.recvErr(5 * time.Second)
		if err != nil {
			break
		}
		sawClose = sawClose || uint32(p.typ) == hvaccess.PktTypeCloseChannel
	}
	if !sawClose {
		t.Fatal("no close")
	}
	if got := s.waitClosed(t); got.Reason != "protocol_violation" {
		t.Fatalf("%+v", got)
	}
	if len(s.attached) != 1 {
		t.Fatalf("Attach called %d times", len(s.attached))
	}
}

func TestUndefinedPacketsAndGarbage(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	for name, bad := range map[string][]byte{
		"service message": pkt(hvaccess.PktTypeServiceMessage),
		"garbage":         bytes.Repeat([]byte{0xff}, 40),
		"huge length":     {1, 0, 0, 0, 0xff, 0xff, 0xff, 0x7f},
		"text frame":      nil,
	} {
		c := dial(t, srv)
		if bad == nil {
			_ = c.c.Write(context.Background(), websocket.MessageText, []byte("hello"))
		} else {
			c.send(bad)
		}
		c.expectGone()
		_ = name
	}
}

func TestChannelNamesAndPortAreRecordedNotUsed(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	c.send(cHandshake(2), cTunnelCreate(0x3f, 1, cookieOf(testToken)), cTunnelAuth("pc"),
		cChannelCreate(22, "other-host.example\u202E\r\n", "second"))
	for i := 0; i < 4; i++ {
		c.recv()
	}
	<-relay
	if len(s.attached) != 1 || s.attached[0] != (attachCall{"other-host.example", 22}) {
		t.Fatalf("attach %+v", s.attached)
	}
}

func TestAttachFailures(t *testing.T) {
	for name, tc := range map[string]struct {
		err  error
		code uint32
		why  string
	}{
		"rights":     {&Denied{"rights_removed"}, hvaccess.EProxyRapAccessDenied, "rights_removed"},
		"feature":    {&Denied{"feature_off"}, hvaccess.EProxyCookieAuthenticationAccessDenied, "feature_off"},
		"capability": {&Denied{"capability_missing"}, hvaccess.EProxyRapAccessDenied, "setup_timeout"},
		"no stream":  {errors.New("agent never connected"), hvaccess.EProxyTsConnectFailed, "setup_timeout"},
	} {
		t.Run(name, func(t *testing.T) {
			s := newFakeSession()
			s.attachFn = func(context.Context, string, uint16) (Conn, error) { return nil, tc.err }
			b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) { return s, nil }}
			_, srv := newServer(t, fastCfg(b))
			c := dial(t, srv)
			c.send(happyOpening("t")...)
			for i := 0; i < 3; i++ {
				c.recv()
			}
			r := c.expectType(hvaccess.PktTypeChannelResponse)
			if r.u32(8) != tc.code || len(r.raw) != 16 {
				t.Fatalf("% x", r.raw)
			}
			if got := s.waitClosed(t); got.Reason != tc.why {
				t.Fatalf("%+v", got)
			}
			c.expectGone()
		})
	}
}

// --- timing ---

func TestNoTokenInTimeEndsTheConnection(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	cfg := fastCfg(b)
	cfg.UpgradeToToken = 150 * time.Millisecond
	_, srv := newServer(t, cfg)
	start := time.Now()
	c := dial(t, srv)
	c.send(cHandshake(2)) // progress does not extend the 10 s (here 150 ms)
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	c.expectGone()
	if d := time.Since(start); d > 2*time.Second {
		t.Fatalf("took %v", d)
	}
	if b.redeemCount() != 0 {
		t.Fatal("redeem")
	}
	// A silent connection too.
	c = dial(t, srv)
	c.expectGone()
}

func TestClientLostAfterSilence(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	cfg := fastCfg(b)
	cfg.ClientLost = 300 * time.Millisecond
	_, srv := newServer(t, cfg)
	c := dial(t, srv)
	openSession(t, c, relay)
	// A keepalive resets the clock.
	time.Sleep(200 * time.Millisecond)
	c.send(cKeepalive())
	time.Sleep(200 * time.Millisecond)
	if n := len(s.closes()); n != 0 {
		t.Fatal("closed while keepalives arrive")
	}
	got := s.waitClosed(t)
	if got.Reason != "client_lost" {
		t.Fatalf("%+v", got)
	}
}

func TestAbruptDisconnectIsClientLostOrClosed(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	rc := openSession(t, c, relay)
	_ = c.c.CloseNow()
	if got := s.waitClosed(t); got.Reason != "client_lost" && got.Reason != "client_closed" {
		t.Fatalf("%+v", got)
	}
	// The relay's end sees the pipe close.
	_ = rc.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, err := rc.Read(make([]byte, 1)); err == nil {
		t.Fatal("the pipe stayed open")
	}
}

func TestWebSocketCloseFromClientIsClientClosed(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	openSession(t, c, relay)
	_ = c.c.Close(websocket.StatusNormalClosure, "")
	if got := s.waitClosed(t); got.Reason != "client_closed" {
		t.Fatalf("%+v", got)
	}
}

func TestTargetEndsTheChannel(t *testing.T) {
	for name, tc := range map[string]struct {
		err    error
		status uint32
	}{
		"clean":   {io.EOF, 0},
		"failure": {errors.New("boom"), 0xA0},
	} {
		t.Run(name, func(t *testing.T) {
			s := newFakeSession()
			rc := &scriptConn{in: make(chan error, 1)}
			s.attachFn = func(context.Context, string, uint16) (Conn, error) { return rc, nil }
			b := &fakeBroker{redeem: func(string, netip.Addr, string) (Session, error) { return s, nil }}
			_, srv := newServer(t, fastCfg(b))
			c := dial(t, srv)
			c.send(happyOpening("t")...)
			for i := 0; i < 4; i++ {
				c.recv()
			}
			rc.in <- tc.err
			p := c.expectType(hvaccess.PktTypeCloseChannel)
			if p.u32(8) != tc.status {
				t.Fatalf("status %#x", p.u32(8))
			}
			c.send(cCloseResponse())
			if got := s.waitClosed(t); got.Reason != "agent_stream_closed" {
				t.Fatalf("%+v", got)
			}
			c.expectGone()
		})
	}
}

// scriptConn is a Conn whose Read returns the error the test sends.
type scriptConn struct{ in chan error }

func (c *scriptConn) Read([]byte) (int, error)         { return 0, <-c.in }
func (c *scriptConn) Write(p []byte) (int, error)      { return len(p), nil }
func (c *scriptConn) Close() error                     { return nil }
func (c *scriptConn) SetWriteDeadline(time.Time) error { return nil }

func newCtxServer(t testing.TB, g *Gateway, ctx context.Context) *httptest.Server {
	t.Helper()
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rctx, cancel := context.WithCancel(r.Context())
		defer cancel()
		go func() {
			select {
			case <-ctx.Done():
				cancel()
			case <-rctx.Done():
			}
		}()
		g.ServeHTTP(w, r.WithContext(rctx))
	}))
	t.Cleanup(srv.Close)
	return srv
}

func TestSlowClientIsCutByTheWriteDeadline(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	cfg := fastCfg(b)
	cfg.WriteDeadline = 200 * time.Millisecond
	_, srv := newServer(t, cfg)
	c := dial(t, srv)
	rc := openSession(t, c, relay)
	// The client stops reading; the relay keeps writing until the socket buffers fill and a write blocks.
	go func() {
		chunk := make([]byte, 60000)
		for {
			if _, err := rc.Write(chunk); err != nil {
				return
			}
		}
	}()
	got := s.waitClosed(t)
	if got.Reason != "slow_viewer" {
		t.Fatalf("%+v", got)
	}
}

// The agent's frames are up to 65,536 bytes; mstsc gets them as DATA packets of at most clientDataChunk, whole and in order.
func TestLargeFramesFromTheTargetAreSplit(t *testing.T) {
	if clientDataChunk > 4096 {
		t.Fatalf("clientDataChunk is %d", clientDataChunk)
	}
	for _, size := range []int{65535, 65536} {
		s := newFakeSession()
		b, relay := okBroker(s)
		_, srv := newServer(t, fastCfg(b))
		c := dial(t, srv)
		rc := openSession(t, c, relay)
		payload := make([]byte, size)
		for i := range payload {
			payload[i] = byte(i * 7)
		}
		go func() { _, _ = rc.Write(payload) }()
		var got []byte
		for len(got) < len(payload) {
			p := c.expectType(hvaccess.PktTypeData)
			cb := int(p.u16(8))
			if cb != len(p.raw)-dataFixed || cb > clientDataChunk {
				t.Fatalf("size %d: cbDataLen %d for %d bytes", size, cb, len(p.raw))
			}
			got = append(got, p.raw[dataFixed:]...)
		}
		if !bytes.Equal(got, payload) {
			t.Fatalf("size %d: payload changed", size)
		}
	}
}

// logLines collects what the gateway logs.
type logLines struct {
	mu  sync.Mutex
	buf bytes.Buffer
}

func (l *logLines) Write(p []byte) (int, error) {
	l.mu.Lock()
	defer l.mu.Unlock()
	return l.buf.Write(p)
}

// ended waits for the tunnel's last line and returns it, and fails if there is more than one.
func (l *logLines) ended(t *testing.T) map[string]any {
	t.Helper()
	for deadline := time.Now().Add(5 * time.Second); ; time.Sleep(10 * time.Millisecond) {
		l.mu.Lock()
		text := l.buf.String()
		l.mu.Unlock()
		var found []map[string]any
		for _, line := range strings.Split(text, "\n") {
			m := map[string]any{}
			if json.Unmarshal([]byte(line), &m) == nil && m["msg"] == "rdgw: tunnel ended" {
				found = append(found, m)
			}
		}
		if len(found) == 1 {
			if strings.Contains(text, testToken) || strings.Contains(text, "CLIENT-PC") {
				t.Fatalf("the log holds the token or the client's name: %s", text)
			}
			return found[0]
		}
		if len(found) > 1 || time.Now().After(deadline) {
			t.Fatalf("%d end lines: %s", len(found), text)
		}
	}
}

func TestTunnelEndIsLogged(t *testing.T) {
	for _, tc := range []struct {
		name string
		end  func(c *client, rc net.Conn)
		want map[string]any
	}{
		{"close frame 1000", func(c *client, _ net.Conn) { go func() { _ = c.c.Close(websocket.StatusNormalClosure, "bye") }() },
			map[string]any{"reason": "client_closed", "ws_close_code": 1000.0, "ws_close_reason": "bye", "client_close_channel": false}},
		{"close frame 1002", func(c *client, _ net.Conn) {
			go func() { _ = c.c.Close(websocket.StatusProtocolError, "bad data") }()
		}, map[string]any{"reason": "client_lost", "ws_close_code": 1002.0, "ws_close_reason": "bad data"}},
		{"connection dropped", func(c *client, _ net.Conn) { _ = c.c.CloseNow() },
			map[string]any{"ws_close_code": nil}},
		{"close channel", func(c *client, _ net.Conn) {
			c.send(cClose())
			c.expectType(hvaccess.PktTypeCloseChannelResponse)
			c.expectGone() // answers the closing handshake, which the gateway waits for
		}, map[string]any{"reason": "client_closed", "client_close_channel": true, "last_write_bytes": 12.0}},
		{"target ends", func(c *client, rc net.Conn) {
			_ = rc.Close()
			c.expectType(hvaccess.PktTypeCloseChannel)
			c.send(cCloseResponse())
			// Answers the closing handshake: the line comes after it, or after
			// the gateway's five-second wait, which is as long as ended waits.
			c.expectGone()
		}, map[string]any{"reason": "agent_stream_closed", "client_close_response": true, "target_read_err": "EOF"}},
	} {
		t.Run(tc.name, func(t *testing.T) {
			logs := &logLines{}
			s := newFakeSession()
			b, relay := okBroker(s)
			cfg := fastCfg(b)
			cfg.Logger = slog.New(slog.NewJSONHandler(logs, nil))
			_, srv := newServer(t, cfg)
			c := dial(t, srv)
			rc := openSession(t, c, relay)
			c.send(cData([]byte("hello")))
			if _, err := io.ReadFull(rc, make([]byte, 5)); err != nil {
				t.Fatal(err)
			}
			go func() { _, _ = rc.Write(make([]byte, clientDataChunk+10)) }()
			c.expectType(hvaccess.PktTypeData)
			c.expectType(hvaccess.PktTypeData)
			tc.end(c, rc)
			line := logs.ended(t)
			for k, v := range tc.want {
				if line[k] != v {
					t.Errorf("%s = %v, want %v (%v)", k, line[k], v, line)
				}
			}
			for k, v := range map[string]any{
				"session": s.id.String(), "kind": hvaccess.KindConsole, "data_in_packets": 1.0, "data_in_bytes": 5.0,
				"data_out_packets": 2.0, "data_out_bytes": float64(clientDataChunk + 10), "data_out_max": float64(clientDataChunk),
			} {
				if line[k] != v {
					t.Errorf("%s = %v, want %v", k, line[k], v)
				}
			}
		})
	}
}

// The tap must find a close frame however the bytes are cut, after frames of every length form.
func TestCloseTapFollowsFrames(t *testing.T) {
	mask := []byte{1, 2, 3, 4}
	frame := func(op byte, p []byte) []byte {
		b := []byte{0x80 | op}
		switch {
		case len(p) < 126:
			b = append(b, 0x80|byte(len(p)))
		case len(p) < 1<<16:
			b = binary.BigEndian.AppendUint16(append(b, 0x80|126), uint16(len(p)))
		default:
			b = binary.BigEndian.AppendUint64(append(b, 0x80|127), uint64(len(p)))
		}
		b = append(b, mask...)
		for i, v := range p {
			b = append(b, v^mask[i%4])
		}
		return b
	}
	stream := bytes.Join([][]byte{
		frame(2, bytes.Repeat([]byte{0x88}, 10)), frame(9, nil), frame(2, make([]byte, 300)), frame(2, make([]byte, 70000)),
		frame(8, append([]byte{0x03, 0xf3}, "oops"...)),
	}, nil)
	for _, step := range []int{1, 7, len(stream)} {
		tap := &closeTap{}
		for i := 0; i < len(stream); i += step {
			tap.see(stream[i:min(i+step, len(stream))])
		}
		got, ok := tap.frame()
		if !ok || got.Code != websocket.StatusInternalError || got.Reason != "oops" {
			t.Fatalf("step %d: %v %+v", step, ok, got)
		}
	}
	tap := &closeTap{}
	tap.see(frame(8, nil))
	if got, ok := tap.frame(); !ok || got.Code != websocket.StatusNoStatusRcvd {
		t.Fatalf("empty close: %v %+v", ok, got)
	}
}

func TestLargeFramesFromTheClientAreAccepted(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	rc := openSession(t, c, relay)
	payload := bytes.Repeat([]byte{0xAB}, 65535)
	go c.send(cData(payload)) // the biggest DATA packet: 65,545 bytes in one WebSocket message, under the open read limit
	got := make([]byte, len(payload))
	if _, err := io.ReadFull(rc, got); err != nil || !bytes.Equal(got, payload) {
		t.Fatalf("relay read %v", err)
	}
}

func TestReadLimitsBeforeAndAfterOpen(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	// Before the channel opens a message over 4 KiB ends the connection (the codec never sees it).
	c := dial(t, srv)
	c.send(cHandshake(2))
	c.expectType(hvaccess.PktTypeHandshakeResponse)
	_ = c.c.Write(context.Background(), websocket.MessageBinary, bytes.Repeat([]byte{0}, 5000))
	c.expectGone()
	// A DATA packet over the pre-auth cap but a valid size is fine once the channel is open.
	c = dial(t, srv)
	rc := openSession(t, c, relay)
	payload := bytes.Repeat([]byte{1}, 10000)
	go c.send(cData(payload))
	got := make([]byte, len(payload))
	if _, err := io.ReadFull(rc, got); err != nil {
		t.Fatal(err)
	}
	// Over the open limit it ends again.
	_ = c.c.Write(context.Background(), websocket.MessageBinary, bytes.Repeat([]byte{0}, hvaccess.NativeLimitReadLimitOpenBytes+1))
	c.expectGone()
}

func TestServerShuttingDown(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	g := New(fastCfg(b))
	ctx, cancel := context.WithCancel(context.Background())
	srv := newCtxServer(t, g, ctx)
	c := dial(t, srv)
	openSession(t, c, relay)
	cancel()
	if got := s.waitClosed(t); got.Reason != "server_stopping" && got.Reason != "client_lost" {
		t.Fatalf("%+v", got)
	}
}

func TestRelayClosingEndsTheTunnel(t *testing.T) {
	// The relay closes its end (rights removed, feature off): the client gets a close and the session is closed once.
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	rc := openSession(t, c, relay)
	_ = rc.Close()
	c.expectType(hvaccess.PktTypeCloseChannel)
	c.send(cKeepalive())
	if got := s.waitClosed(t); got.Reason != "agent_stream_closed" {
		t.Fatalf("%+v", got)
	}
	time.Sleep(100 * time.Millisecond)
	if n := len(s.closes()); n != 1 {
		t.Fatalf("closed %d times", n)
	}
}

func TestDataWriteToRelayFails(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	rc := openSession(t, c, relay)
	_ = rc.Close()
	c.send(cData([]byte("x")))
	if got := s.waitClosed(t); got.Reason != "agent_stream_closed" {
		t.Fatalf("%+v", got)
	}
}

func TestEmptyDataIsHarmless(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	c := dial(t, srv)
	rc := openSession(t, c, relay)
	c.send(cData(nil), cData([]byte("a")))
	buf := make([]byte, 1)
	if _, err := io.ReadFull(rc, buf); err != nil || buf[0] != 'a' {
		t.Fatalf("%v %q", err, buf)
	}
}

func TestSessionIDIsAvailable(t *testing.T) {
	_ = newFakeSession().ID()
}
