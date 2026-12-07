//go:build integration

package relay

import (
	"context"
	"encoding/json"
	"errors"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"
	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The whole path with nothing faked but the host's agent (ADR-0104): the real server relay, the real guacd 1.6.0 container of
// deploy/docker-compose.yml on an isolated bridge, and a real RDP server (an xrdp container) behind a stand-in agent tunnel.
// The stand-in does what the real agent's relay does after its proofs: it dials the target and copies bytes both ways between
// the server's agent stream and the target (for a console it drops the one pre-connection PDU, as VMMS does, after checking it
// names the VM). This closes "no test against a real guacd" (WP-A1's guacd-check.sh covers the image, A2's tests covered the
// protocol against a fake guacd).
//
// It needs Docker containers it does not start itself; scripts/e2e/hyperv-console.sh starts and removes them:
//
//	EASYRMM_TEST_REAL_GUACD=1      turn it on (without it the tests skip: no Docker is assumed on a developer machine)
//	EASYRMM_TEST_GUACD_ADDRESS     guacd's address on its bridge (default 172.31.253.2)
//	EASYRMM_TEST_GUACD_GATEWAY     the bridge's gateway, where the server listens for guacd (default 172.31.253.1)
//	EASYRMM_TEST_XRDP              the RDP server's host:port (default 127.0.0.1:13389)
//	EASYRMM_TEST_XRDP_USER / _PASS the account of the RDP server (default ubuntu / ubuntu)
//	EASYRMM_TEST_HARNESS_DIR       also leave a session open for a browser (the Playwright spec); see harness below
func realGuacdEnv(t *testing.T) (*env, string) {
	t.Helper()
	if os.Getenv("EASYRMM_TEST_REAL_GUACD") == "" {
		t.Skip("set EASYRMM_TEST_REAL_GUACD=1 with the containers of scripts/e2e/hyperv-console.sh running to test against a real guacd")
	}
	addr := envOr("EASYRMM_TEST_GUACD_ADDRESS", "172.31.253.2")
	gw := envOr("EASYRMM_TEST_GUACD_GATEWAY", "172.31.253.1")
	e := newEnvWith(t, func(*env) Guacd {
		return Guacd{Addr: net.JoinHostPort(addr, "4822"), Gateway: netip.MustParseAddr(gw), Peer: netip.MustParseAddr(addr)}
	})
	return e, envOr("EASYRMM_TEST_XRDP", "127.0.0.1:13389")
}

func envOr(k, d string) string {
	if v := os.Getenv(k); v != "" {
		return v
	}
	return d
}

// standIn is the host agent for one session: it connects to the target, dials the server's agent stream with the one-time token
// and says ready, then copies. It records when each step happened.
type standIn struct {
	ws      *websocket.Conn
	ctx     context.Context
	cancel  context.CancelFunc
	target  net.Conn
	readyAt time.Time
	toGuest atomicCount
	toGuacd atomicCount
	done    chan struct{}
}

type atomicCount struct {
	mu sync.Mutex
	n  int64
}

func (c *atomicCount) add(n int) { c.mu.Lock(); c.n += int64(n); c.mu.Unlock() }
func (c *atomicCount) get() int64 {
	c.mu.Lock()
	defer c.mu.Unlock()
	return c.n
}

// startStandIn runs the stand-in tunnel for an opened session to the RDP server at target. For a console, vmID is the VM whose
// pre-connection PDU the first bytes must carry.
func (e *env) startStandIn(o *openedSession, kind, vmID, target string) *standIn {
	e.t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	conn, err := (&net.Dialer{Timeout: 10 * time.Second}).DialContext(ctx, "tcp", target)
	if err != nil {
		cancel()
		e.t.Fatalf("the RDP server at %s: %v", target, err)
	}
	h := http.Header{}
	h.Set(hvaccess.AgentTokenHeader, o.token)
	ws, resp, err := websocket.Dial(ctx, e.wsURL("/agent/"+o.res.SessionID.String()), &websocket.DialOptions{Subprotocols: []string{hvaccess.SubprotocolAgent}, HTTPHeader: h})
	closeBody(resp)
	if err != nil {
		cancel()
		_ = conn.Close()
		e.t.Fatalf("the agent stream: %v", err)
	}
	ws.SetReadLimit(1 << 20)
	s := &standIn{ws: ws, ctx: ctx, cancel: cancel, target: conn, done: make(chan struct{})}
	ready, _ := json.Marshal(hvaccess.ControlFrame{T: hvaccess.ControlReady})
	if err := ws.Write(ctx, websocket.MessageText, ready); err != nil {
		e.t.Fatal(err)
	}
	s.readyAt = time.Now()
	var wg sync.WaitGroup
	wg.Add(2)
	// guacd's bytes to the target; a text frame is the server's control (ping, close).
	go func() {
		defer wg.Done()
		defer cancel()
		defer func() { _ = conn.Close() }()
		var pending []byte
		stripped := kind != hvaccess.KindConsole
		for {
			typ, data, err := ws.Read(ctx)
			if err != nil {
				return
			}
			if typ == websocket.MessageText {
				var f hvaccess.ControlFrame
				if json.Unmarshal(data, &f) != nil {
					continue
				}
				switch f.T {
				case hvaccess.ControlPing:
					pong, _ := json.Marshal(hvaccess.ControlFrame{T: hvaccess.ControlPong})
					_ = ws.Write(ctx, websocket.MessageText, pong)
				case hvaccess.ControlClose:
					return
				}
				continue
			}
			s.toGuest.add(len(data))
			if !stripped {
				pending = append(pending, data...)
				n, _, err := hvaccess.ParsePCB(pending, vmID, false)
				if errors.Is(err, hvaccess.ErrPCBShort) {
					continue
				}
				if err != nil {
					e.t.Errorf("the console's first bytes are not the VM's pre-connection PDU: %v (%d bytes: %x)", err, len(pending), pending)
					return
				}
				data, pending, stripped = append([]byte(nil), pending[n:]...), nil, true
				if len(data) == 0 {
					continue
				}
			}
			if _, err := conn.Write(data); err != nil {
				return
			}
		}
	}()
	// The target's bytes to guacd.
	go func() {
		defer wg.Done()
		defer cancel()
		defer func() { _ = conn.Close() }()
		buf := make([]byte, 32<<10)
		for {
			n, err := conn.Read(buf)
			if n > 0 {
				s.toGuacd.add(n)
				if ws.Write(ctx, websocket.MessageBinary, buf[:n]) != nil {
					return
				}
			}
			if err != nil {
				return
			}
		}
	}()
	go func() { wg.Wait(); close(s.done) }()
	e.t.Cleanup(s.stop)
	return s
}

func (s *standIn) stop() {
	s.cancel()
	_ = s.target.Close()
	_ = s.ws.CloseNow()
}

// drawn is what a viewer saw of the session's frames.
type drawn struct {
	size, img, blob, sync bool
	firstFrame, firstDraw time.Duration
	frames                int
}

// watchFrames reads the viewer stream the way the page does (it answers sync) until a frame has been drawn or the time is up.
func watchFrames(t *testing.T, br *fakeBrowser, since time.Time, within time.Duration) drawn {
	t.Helper()
	var d drawn
	deadline := time.After(within)
	for {
		select {
		case f, ok := <-br.frames:
			if !ok {
				t.Fatalf("the viewer stream closed before a frame was drawn (saw %+v)", d)
			}
			d.frames++
			if d.firstFrame == 0 {
				d.firstFrame = time.Since(since)
			}
			switch {
			case strings.HasPrefix(f, "4.size,"):
				d.size = true
			case strings.HasPrefix(f, "3.img,"):
				d.img = true
			case strings.HasPrefix(f, "4.blob,"):
				d.blob = true
			case strings.HasPrefix(f, "4.sync,"):
				d.sync = true
				// "4.sync,<n>.<timestamp>[,...];": the page answers with the same timestamp, which lets guacd go on.
				if parts := strings.SplitN(strings.TrimSuffix(f, ";"), ",", 3); len(parts) >= 2 {
					br.send(t, []byte("4.sync,"+parts[1]+";"))
				}
			}
			if d.size && d.img && d.blob {
				if d.firstDraw == 0 {
					d.firstDraw = time.Since(since)
				}
				return d
			}
		case <-deadline:
			t.Fatalf("no frame was drawn within %s (saw %+v)", within, d)
		}
	}
}

// A guest remote desktop session (security=any) to a real RDP server through the real guacd: the handshake, the credentials
// guacd signs in with, and drawing instructions that a viewer would paint.
func TestRealGuacdGuestRDPDrawsAFrame(t *testing.T) {
	e, target := realGuacdEnv(t)
	opened := time.Now()
	in := e.guestIn(e.vm, e.admin, "10.77.0.11")
	in.Credential = CredentialInput{Username: envOr("EASYRMM_TEST_XRDP_USER", "ubuntu"), Password: hvaccess.Secret(envOr("EASYRMM_TEST_XRDP_PASS", "ubuntu"))}
	in.Size = Size{Width: 1024, Height: 768}
	o := e.open(e.admin, in)
	tOpen := time.Since(opened)
	s := e.startStandIn(o, hvaccess.KindGuestRDP, e.vm, target)
	e.as(e.admin)
	br, resp, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err != nil {
		t.Fatalf("browser: %v", err)
	}
	if first := br.next(t); !strings.HasPrefix(first, "0.,36."+o.res.SessionID.String()) {
		t.Fatalf("the tunnel's first message: %q", first)
	}
	connected := time.Now()
	d := watchFrames(t, br, connected, 40*time.Second)
	// Where the time went (the server and guacd, with a stand-in agent that answers at once): the open request, then from the
	// viewer's connection to its first frame and to the first drawn one. The real agent adds its host read (7 to 9 s on the test host).
	t.Logf("timing: open request %s; viewer connected to first frame %s, to first drawn frame %s; %d frames; stand-in ready %s after the open",
		tOpen.Round(time.Millisecond), d.firstFrame.Round(time.Millisecond), d.firstDraw.Round(time.Millisecond), d.frames, s.readyAt.Sub(opened).Round(time.Millisecond))
	if s.toGuacd.get() == 0 || s.toGuest.get() == 0 {
		t.Errorf("bytes through the tunnel: to guacd %d, to the RDP server %d", s.toGuacd.get(), s.toGuest.get())
	}
	if st, _ := e.sessionRow(o.res.SessionID); st != "open" {
		t.Errorf("state %s", st)
	}
	// Ending the session closes the tunnel and the row.
	e.svc.EndForDevices(e.ctx, []uuid.UUID{e.host})
	if r := e.waitClosed(o.res.SessionID); r != hvaccess.CloseDeviceMoved {
		t.Errorf("reason %s", r)
	}
	select {
	case <-s.done:
	case <-time.After(5 * time.Second):
		t.Error("the stand-in agent's tunnel did not end")
	}
}

// A console session (security=vmconnect, the VM's ID as the pre-connection blob) through the real guacd. The target here is
// an ordinary RDP server behind the stand-in, which drops the pre-connection PDU as VMMS does and is the only thing the test
// can say about the console against real software here. Whether FreeRDP's vmconnect handshake completes against xrdp's own
// security negotiation is what the run shows; the console against VMMS itself was proven in the spike (S-A1, S-A2) and is
// proven again through a server in P-A.
func TestRealGuacdConsoleSendsThePreConnectionBlob(t *testing.T) {
	e, target := realGuacdEnv(t)
	in := e.consoleIn(e.vm, e.admin)
	in.Credential = CredentialInput{Username: envOr("EASYRMM_TEST_XRDP_USER", "ubuntu"), Password: hvaccess.Secret(envOr("EASYRMM_TEST_XRDP_PASS", "ubuntu"))}
	o := e.open(e.admin, in)
	s := e.startStandIn(o, hvaccess.KindConsole, e.vm, target)
	e.as(e.admin)
	br, resp, err := e.dialBrowser(o.res.SessionID, o.res.Ticket, e.srv.URL)
	closeBody(resp)
	if err != nil {
		t.Fatalf("browser: %v", err)
	}
	_ = br.next(t)
	// The first bytes guacd sent through the tunnel were the VM's pre-connection PDU (the stand-in fails the test if not).
	deadline := time.Now().Add(15 * time.Second)
	for s.toGuest.get() == 0 && time.Now().Before(deadline) {
		time.Sleep(50 * time.Millisecond)
	}
	if s.toGuest.get() == 0 {
		t.Fatal("guacd sent nothing through the tunnel")
	}
	t.Logf("the console's first bytes carried the VM's pre-connection PDU; %d bytes from guacd, %d from the target so far", s.toGuest.get(), s.toGuacd.get())
}

// harness leaves one real session open for a browser: the Playwright spec (web/e2e/hyperv-console.spec.ts) loads the viewer page
// in Chromium, which connects to this server's stream with the ticket and must draw the RDP server's screen. The test writes
// session.json in EASYRMM_TEST_HARNESS_DIR and serves until the file stop appears there.
func TestRealGuacdHarnessForTheBrowser(t *testing.T) {
	dir := os.Getenv("EASYRMM_TEST_HARNESS_DIR")
	if dir == "" {
		t.Skip("EASYRMM_TEST_HARNESS_DIR is not set")
	}
	e, target := realGuacdEnv(t)
	port := envOr("EASYRMM_TEST_HARNESS_PORT", "18199")
	// The viewer's stream on a fixed port, where the web preview proxies it. The agent stand-in keeps using the test server.
	ln, err := net.Listen("tcp", "127.0.0.1:"+port)
	if err != nil {
		t.Fatal(err)
	}
	// In production the TLS edge forwards the public Host, which is the page's own origin, so the stream's Origin check passes; the
	// web preview does not rewrite Host for a WebSocket, so this stands in for the edge.
	inner := e.srv.Config.Handler
	edge := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if o, err := url.Parse(r.Header.Get("Origin")); err == nil && o.Host != "" {
			r.Host = o.Host
		}
		// The contract's stream path is /api/v1/hyperv/relay/{id}/stream; this test's mux has /stream/{id}.
		if id, ok := strings.CutSuffix(strings.TrimPrefix(r.URL.Path, "/api/v1/hyperv/relay/"), "/stream"); ok && id != r.URL.Path {
			r.URL.Path = "/stream/" + id
		}
		inner.ServeHTTP(w, r)
	})
	web := &http.Server{Handler: edge, ReadHeaderTimeout: 10 * time.Second}
	go func() { _ = web.Serve(ln) }()
	t.Cleanup(func() { _ = web.Close() })
	e.as(e.admin)
	if err := os.WriteFile(filepath.Join(dir, "ready"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	// A session's ticket lives 30 seconds, so it is opened when the spec asks (it creates the file "want"), not before.
	stop := filepath.Join(dir, "stop")
	want := filepath.Join(dir, "want")
	for i := 0; i < 1200; i++ {
		if _, err := os.Stat(want); err == nil {
			break
		}
		if _, err := os.Stat(stop); err == nil {
			return
		}
		time.Sleep(500 * time.Millisecond)
	}
	in := e.guestIn(e.vm, e.admin, "10.77.0.11")
	in.Credential = CredentialInput{Username: envOr("EASYRMM_TEST_XRDP_USER", "ubuntu"), Password: hvaccess.Secret(envOr("EASYRMM_TEST_XRDP_PASS", "ubuntu"))}
	in.Size = Size{Width: 1024, Height: 720}
	o := e.open(e.admin, in)
	e.startStandIn(o, hvaccess.KindGuestRDP, e.vm, target)
	out, _ := json.Marshal(map[string]any{"sessionId": o.res.SessionID, "streamPath": o.res.StreamPath, "ticket": o.res.Ticket, "endsAt": o.res.HardEndsAt, "vmId": e.vm})
	if err := os.WriteFile(filepath.Join(dir, "session.json"), out, 0o600); err != nil {
		t.Fatal(err)
	}
	for i := 0; i < 600; i++ {
		if _, err := os.Stat(stop); err == nil {
			break
		}
		time.Sleep(time.Second)
	}
	if st, reason := e.sessionRow(o.res.SessionID); st != "closed" {
		t.Logf("session left %s", st)
	} else if reason != nil {
		t.Logf("closed: %s", *reason)
	}
	t.Logf("the relay's log:\n%s", e.logs.String())
}
