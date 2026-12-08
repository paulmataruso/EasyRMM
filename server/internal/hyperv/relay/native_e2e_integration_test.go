//go:build integration

// A WebSocket dial answers with a response whose body is already empty (the library closes the upgrade), so there is nothing to close.
//
//nolint:bodyclose
package relay

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
	"unicode/utf16"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/rdgw"
)

// The end of the edge, as a Windows computer sees it: a Go client plays the spike's mstsc captures (M-1 for a computer's own
// Remote Desktop, M-3 for a virtual machine's console) with a fresh token in the tunnel create, over a real HTTP server whose
// handler is the gateway's edge case, through the real broker (arming, redemption, audit) and the native front, to a fake agent
// on the agent stream. The agent gets the client's bytes whole and in order, the client gets the agent's, and the rows and the
// audit are those of a real session.

type captured struct {
	c2s, s2c [][]byte
	head     string
}

// loadCaptured returns the capture's richest gateway connection: the one that went on to carry data.
func loadCaptured(t *testing.T, name string) captured {
	t.Helper()
	f, err := os.Open(filepath.Join("..", "..", "rdgw", "testdata", "captures", name))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	byConn := map[int]*captured{}
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 8<<20)
	for sc.Scan() {
		var e struct {
			Conn int    `json:"conn"`
			Dir  string `json:"dir"`
			Kind string `json:"kind"`
			Op   int    `json:"op"`
			B64  string `json:"b64"`
			Text string `json:"text"`
		}
		if err := json.Unmarshal(sc.Bytes(), &e); err != nil {
			t.Fatal(err)
		}
		c := byConn[e.Conn]
		if c == nil {
			c = &captured{}
			byConn[e.Conn] = c
		}
		switch {
		case e.Kind == "http-head" && e.Dir == "c2s":
			c.head = e.Text
		case e.Kind == "ws-frame" && e.Op == 2:
			b, err := base64.StdEncoding.DecodeString(e.B64)
			if err != nil {
				t.Fatal(err)
			}
			if e.Dir == "c2s" {
				c.c2s = append(c.c2s, b)
			} else {
				c.s2c = append(c.s2c, b)
			}
		}
	}
	var best *captured
	for _, c := range byConn {
		if strings.HasPrefix(c.head, "RDG_OUT_DATA /remoteDesktopGateway/") && (best == nil || len(c.c2s) > len(best.c2s)) {
			best = c
		}
	}
	if best == nil {
		t.Fatalf("%s holds no gateway connection", name)
	}
	return *best
}

func pktType(b []byte) uint32 { return uint32(binary.LittleEndian.Uint16(b)) }

// dataPayload is a DATA packet's bytes for the target (the packet is 8 bytes of header, a 16 bit length, then them).
func dataPayload(t *testing.T, b []byte) []byte {
	t.Helper()
	if len(b) < 10 || int(binary.LittleEndian.Uint16(b[8:])) != len(b)-10 {
		t.Fatalf("a captured DATA packet of %d bytes", len(b))
	}
	return b[10:]
}

func packet(typ uint32, body ...[]byte) []byte {
	b := bytes.Join(body, nil)
	h := make([]byte, 8, 8+len(b))
	binary.LittleEndian.PutUint16(h, uint16(typ))
	binary.LittleEndian.PutUint32(h[4:], uint32(8+len(b)))
	return append(h, b...)
}

// withToken is the captured tunnel create with the capture's own token replaced.
func withToken(t *testing.T, frame []byte, token string) []byte {
	t.Helper()
	p, err := rdgw.DecodePacket(frame)
	if err != nil {
		t.Fatal(err)
	}
	tc := p.(rdgw.TunnelCreate)
	cookie := make([]byte, 0, 2*len(token))
	for _, u := range utf16.Encode([]rune(token)) {
		cookie = binary.LittleEndian.AppendUint16(cookie, u)
	}
	body := [][]byte{binary.LittleEndian.AppendUint32(nil, tc.Caps), binary.LittleEndian.AppendUint16(nil, tc.Fields), {0, 0}}
	if tc.Fields&uint16(hvaccess.TunnelFieldReauth) != 0 {
		body = append(body, make([]byte, 8))
	}
	body = append(body, binary.LittleEndian.AppendUint16(nil, uint16(len(cookie))), cookie)
	return packet(hvaccess.PktTypeTunnelCreate, body...)
}

// rdgMethod makes the upgrade request RDG_OUT_DATA, as mstsc does.
type rdgMethod struct{ base http.RoundTripper }

func (m rdgMethod) RoundTrip(r *http.Request) (*http.Response, error) {
	r = r.Clone(r.Context())
	r.Method = hvaccess.GatewayMethod
	return m.base.RoundTrip(r)
}

func readPacket(t *testing.T, ws *websocket.Conn) []byte {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	_, b, err := ws.Read(ctx)
	if err != nil {
		t.Fatalf("read: %v", err)
	}
	return b
}

func writePacket(t *testing.T, ws *websocket.Conn, b []byte) {
	t.Helper()
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	if err := ws.Write(ctx, websocket.MessageBinary, b); err != nil {
		t.Fatalf("write: %v", err)
	}
}

// edgeServer is the server's edge case on a real listener, the gateway on the broker of this service.
func (n *nenv) edgeServer() (*rdgw.Gateway, *httptest.Server) {
	gw := n.svc.NewGateway(GatewayOptions{ClientAddr: func(*http.Request) netip.Addr { return n.ip }})
	srv := httptest.NewServer(gw.Edge(func() string { return n.gateway }, http.NotFoundHandler()))
	n.t.Cleanup(srv.Close)
	return gw, srv
}

func (n *nenv) dialEdge(srv *httptest.Server, head string) *websocket.Conn {
	n.t.Helper()
	h := http.Header{}
	for _, l := range strings.Split(head, "\r\n")[1:] {
		if k, v, ok := strings.Cut(l, ": "); ok {
			switch strings.ToLower(k) {
			case "host", "upgrade", "connection", "sec-websocket-key", "sec-websocket-version", "user-agent":
			default:
				h.Set(k, v)
			}
		}
	}
	ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
	defer cancel()
	ws, _, err := websocket.Dial(ctx, srv.URL+hvaccess.GatewayPath, &websocket.DialOptions{
		HTTPClient: &http.Client{Transport: rdgMethod{http.DefaultTransport.(*http.Transport).Clone()}}, HTTPHeader: h, Host: n.gateway,
		CompressionMode: websocket.CompressionDisabled})
	if err != nil {
		n.t.Fatalf("the edge refused mstsc's upgrade: %v", err)
	}
	ws.SetReadLimit(1 << 20)
	n.t.Cleanup(func() { _ = ws.CloseNow() })
	return ws
}

// playAgent waits for the job the channel create pushed, dials the stream with its token, and says ready.
func (n *nenv) playAgent(sessionID uuid.UUID, host uuid.UUID, action string, before int) *fakeAgent {
	n.t.Helper()
	var job startedJob
	for i := 0; i < 400; i++ {
		if n.jobs.count() > before {
			var ok bool
			if job, ok = n.jobs.last(action); ok {
				break
			}
		}
		time.Sleep(25 * time.Millisecond)
	}
	if job.action == "" {
		n.t.Fatalf("the agent was not told (%s)", action)
	}
	var params struct {
		Token string `json:"token"`
	}
	if err := json.Unmarshal(job.params, &params); err != nil {
		n.t.Fatal(err)
	}
	n.mu.Lock()
	n.device = host
	n.mu.Unlock()
	ag, resp, err := n.dialAgent(sessionID, params.Token, true)
	closeBody(resp)
	if err != nil {
		n.t.Fatalf("agent: %v", err)
	}
	ag.control(n.t, hvaccess.ControlFrame{T: hvaccess.ControlReady})
	return ag
}

// replay plays one capture through the edge. It returns the bytes the agent received and the session's close reason.
func (n *nenv) replay(name string, res *NativeResult, host uuid.UUID, action string) (toAgent []byte, closed string) {
	n.t.Helper()
	cc := loadCaptured(n.t, name)
	n.svc.native.armed.reset()
	_, srv := n.edgeServer()
	ws := n.dialEdge(srv, cc.head)
	token := tokenOf(n.t, res)
	n.as(n.admin)

	var wantToAgent, wantToClient []byte
	for _, p := range cc.s2c {
		if pktType(p) == hvaccess.PktTypeData {
			wantToClient = append(wantToClient, dataPayload(n.t, p)...)
		}
	}
	var agent *fakeAgent
	var closeFrame []byte
	for _, f := range cc.c2s {
		switch pktType(f) {
		case hvaccess.PktTypeTunnelCreate:
			writePacket(n.t, ws, withToken(n.t, f, token))
		case hvaccess.PktTypeData:
			writePacket(n.t, ws, f)
			wantToAgent = append(wantToAgent, dataPayload(n.t, f)...)
			continue
		case hvaccess.PktTypeCloseChannel:
			closeFrame = f
			continue
		case hvaccess.PktTypeChannelCreate:
			before := n.jobs.count()
			writePacket(n.t, ws, f)
			agent = n.playAgent(res.SessionID, host, action, before)
		default:
			writePacket(n.t, ws, f)
		}
		switch pktType(f) {
		case hvaccess.PktTypeHandshakeRequest, hvaccess.PktTypeTunnelCreate, hvaccess.PktTypeTunnelAuth, hvaccess.PktTypeChannelCreate:
			got := readPacket(n.t, ws)
			want := map[uint32]uint32{hvaccess.PktTypeHandshakeRequest: hvaccess.PktTypeHandshakeResponse, hvaccess.PktTypeTunnelCreate: hvaccess.PktTypeTunnelResponse,
				hvaccess.PktTypeTunnelAuth: hvaccess.PktTypeTunnelAuthResponse, hvaccess.PktTypeChannelCreate: hvaccess.PktTypeChannelResponse}[pktType(f)]
			if pktType(got) != want {
				n.t.Fatalf("the answer to packet %#x is %#x, want %#x", pktType(f), pktType(got), want)
			}
			if pktType(f) != hvaccess.PktTypeHandshakeRequest && binary.LittleEndian.Uint32(got[8:]) != 0 {
				n.t.Fatalf("packet %#x was refused with %#x", pktType(f), binary.LittleEndian.Uint32(got[8:]))
			}
		}
	}
	if agent == nil {
		n.t.Fatal("the capture never opened a channel")
	}
	// The target's bytes to the client: one agent frame per captured packet, whole.
	go func() {
		for _, p := range cc.s2c {
			if pktType(p) == hvaccess.PktTypeData {
				if err := agent.ws.Write(agent.ctx, websocket.MessageBinary, dataPayload(n.t, p)); err != nil {
					return
				}
			}
		}
	}()
	var gotToClient []byte
	for len(gotToClient) < len(wantToClient) {
		p := readPacket(n.t, ws)
		if pktType(p) != hvaccess.PktTypeData {
			n.t.Fatalf("a packet of type %#x while the target's data was expected", pktType(p))
		}
		gotToClient = append(gotToClient, dataPayload(n.t, p)...)
	}
	if !bytes.Equal(gotToClient, wantToClient) {
		n.t.Error("the bytes for the client changed on the way")
	}
	// The client's bytes to the target, whole and in order.
	for len(toAgent) < len(wantToAgent) {
		f := agent.next(n.t)
		if f.typ == websocket.MessageBinary {
			toAgent = append(toAgent, f.data...)
		}
	}
	if !bytes.Equal(toAgent, wantToAgent) {
		n.t.Error("the bytes for the target changed on the way")
	}
	// A client that ends it: the close is answered and the session closes as the client's.
	if closeFrame == nil {
		closeFrame = packet(hvaccess.PktTypeCloseChannel, []byte{0, 0, 0, 0})
	}
	writePacket(n.t, ws, closeFrame)
	if got := readPacket(n.t, ws); pktType(got) != hvaccess.PktTypeCloseChannelResponse {
		n.t.Fatalf("the close was answered with %#x", pktType(got))
	}
	return toAgent, n.waitClosed(res.SessionID)
}

func TestEdgeEndToEndDeviceRDP(t *testing.T) {
	n := newNative(t)
	res := n.mustMint(n.admin, n.dev)
	toAgent, closed := n.replay("M-1.jsonl", res, n.dev, hvaccess.ActionRemoteRDPRelayOpen)
	if closed != hvaccess.CloseClientClosed || len(toAgent) == 0 {
		t.Errorf("closed as %q after %d bytes", closed, len(toAgent))
	}
	if n.count(hvaccess.AuditRdgwTunnelOpen) != 1 || n.count(hvaccess.AuditRemoteRDPNativeClose) != 1 {
		t.Errorf("audit rows: open %d, close %d", n.count(hvaccess.AuditRdgwTunnelOpen), n.count(hvaccess.AuditRemoteRDPNativeClose))
	}
	// The token was single use: the same file again meets a spent token, which the gateway answers like any refusal, and the
	// broker audits as a used token with its session.
	n.svc.native.armed.reset()
	if n.svc.Armed(KeyFor(n.ip)) {
		t.Error("nothing is outstanding after the session: the gateway is unarmed again")
	}
	if _, err := n.redeem(tokenOf(t, res)); err == nil {
		t.Error("a spent token redeemed")
	} else {
		denial(t, err, "used")
	}
}

func TestEdgeEndToEndConsole(t *testing.T) {
	n := newNative(t)
	res, err := n.svc.Download(n.ctx, n.admin.caller, DownloadInput{Host: n.host, VMID: n.vm, WebSession: n.admin.web, Kind: hvaccess.KindConsole})
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(res.RDPText(), "pcb:s:"+n.vm+"\r\n") {
		t.Fatalf("the console file:\n%s", res.RDPText())
	}
	toAgent, closed := n.replay("M-3.jsonl", res, n.host, hvaccess.ActionRelayOpen)
	if closed != hvaccess.CloseClientClosed || len(toAgent) == 0 {
		t.Errorf("closed as %q after %d bytes", closed, len(toAgent))
	}
}

// Nothing outstanding, a wrong token and a locked-out client: the edge answers what it must, and a client that guesses is
// locked out and audited once.
func TestEdgeEndToEndRefusals(t *testing.T) {
	n := newNative(t)
	_, srv := n.edgeServer()
	cc := loadCaptured(t, "M-1.jsonl")
	dial := func() (*http.Response, error) {
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		_, resp, err := websocket.Dial(ctx, srv.URL+hvaccess.GatewayPath, &websocket.DialOptions{
			HTTPClient: &http.Client{Transport: rdgMethod{http.DefaultTransport.(*http.Transport).Clone()}}, Host: n.gateway})
		return resp, err
	}
	// Unarmed: a 404 before any upgrade.
	n.svc.native.armed.reset()
	if resp, err := dial(); err == nil || resp == nil || resp.StatusCode != 404 {
		t.Fatalf("unarmed: %v %v", resp, err)
	}
	// Armed by a download, a wrong token is refused at tunnel auth with the generic answer, and recorded as unknown.
	res := n.mustMint(n.admin, n.dev)
	n.svc.native.armed.reset()
	ws := n.dialEdge(srv, cc.head)
	var create []byte
	for _, f := range cc.c2s {
		if pktType(f) == hvaccess.PktTypeTunnelCreate {
			create = f
		}
	}
	guess := func(ws *websocket.Conn) {
		writePacket(t, ws, cc.c2s[0])
		readPacket(t, ws)
		writePacket(t, ws, withToken(t, create, "ergw1_"+strings.Repeat("A", 43)))
		writePacket(t, ws, cc.c2s[2])
		got := readPacket(t, ws)
		if pktType(got) == hvaccess.PktTypeTunnelAuthResponse && binary.LittleEndian.Uint32(got[8:]) == 0 {
			t.Error("a token nobody made opened a tunnel")
		}
	}
	guess(ws)
	waitForCount := func(action string, want int) {
		for i := 0; i < 100 && n.count(action) < want; i++ {
			time.Sleep(50 * time.Millisecond)
		}
		if n.count(action) != want {
			t.Errorf("%s rows: %d, want %d", action, n.count(action), want)
		}
	}
	waitForCount(hvaccess.AuditRdgwUnknownToken, 1)
	// Ten failed redemptions from one address lock it out: one audit row, and a 404 before the upgrade from then on, even though a
	// token is outstanding. The gateway's own report of the unknown tokens is not a second audit row.
	for range hvaccess.NativeLimitFailedRedemptionsPerKey - 1 {
		n.svc.native.armed.reset()
		guess(n.dialEdge(srv, cc.head))
	}
	waitForCount(hvaccess.AuditRdgwLockout, 1)
	if resp, err := dial(); err == nil || resp == nil || resp.StatusCode != 404 {
		t.Errorf("locked out: %v %v", resp, err)
	}
	if n.count(hvaccess.AuditRdgwUnknownToken) != 1 {
		t.Errorf("unknown-token rows: %d (one aggregated row per key per 10 minutes)", n.count(hvaccess.AuditRdgwUnknownToken))
	}
	// The real token is still good for the person it was made for.
	if _, err := n.redeem(tokenOf(t, res)); err != nil {
		t.Errorf("the guesses spent the real token: %v", err)
	}
}
