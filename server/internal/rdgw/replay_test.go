package rdgw

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"encoding/binary"
	"encoding/json"
	"io"
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The spike's captures (testdata/captures, from mstsc 10.0.26100 and FreeRDP 3 against a stock gateway), replayed against
// this gateway with a fresh token spliced into the tunnel create.

type capEvent struct {
	Conn  int    `json:"conn"`
	Dir   string `json:"dir"`
	Kind  string `json:"kind"`
	Op    int    `json:"op"`
	B64   string `json:"b64"`
	Text  string `json:"text"`
	Total int    `json:"frames_total"`
}

type capConn struct {
	head    string
	c2s     [][]byte // binary frames, in order
	s2c     [][]byte
	pings   int
	cutTail bool // the capture holds only the first frames of this direction
}

func loadCapture(t testing.TB, name string) []*capConn {
	t.Helper()
	f, err := os.Open(filepath.Join("testdata", "captures", name))
	if err != nil {
		t.Fatal(err)
	}
	defer f.Close()
	byConn := map[int]*capConn{}
	var order []int
	sc := bufio.NewScanner(f)
	sc.Buffer(make([]byte, 1<<20), 8<<20)
	for sc.Scan() {
		var e capEvent
		if err := json.Unmarshal(sc.Bytes(), &e); err != nil {
			t.Fatal(err)
		}
		c := byConn[e.Conn]
		if c == nil {
			c = &capConn{}
			byConn[e.Conn] = c
			order = append(order, e.Conn)
		}
		switch e.Kind {
		case "http-head":
			if e.Dir == "c2s" {
				c.head = e.Text
			}
		case "truncated":
			c.cutTail = true
		case "ws-frame":
			if e.Op != 2 {
				c.pings++
				continue
			}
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
	if err := sc.Err(); err != nil {
		t.Fatal(err)
	}
	var out []*capConn
	for _, n := range order {
		if c := byConn[n]; strings.HasPrefix(c.head, "RDG_OUT_DATA /remoteDesktopGateway/") {
			out = append(out, c)
		}
	}
	return out
}

func headersOf(head string) http.Header {
	h := http.Header{}
	for _, l := range strings.Split(head, "\r\n")[1:] {
		k, v, ok := strings.Cut(l, ": ")
		if !ok {
			continue
		}
		switch strings.ToLower(k) {
		case "host", "upgrade", "connection", "sec-websocket-key", "sec-websocket-version", "user-agent":
		default:
			h.Set(k, v)
		}
	}
	return h
}

func ctrlType(b []byte) uint32 { return uint32(binary.LittleEndian.Uint16(b)) }

func payloadOf(t *testing.T, b []byte) []byte {
	t.Helper()
	if cb := int(binary.LittleEndian.Uint16(b[8:])); cb != len(b)-dataFixed {
		t.Fatalf("captured DATA packet: cbDataLen %d for %d bytes", cb, len(b))
	}
	return b[dataFixed:]
}

func TestReplayCaptures(t *testing.T) {
	for _, name := range []string{"M-1.jsonl", "M-3.jsonl", "M-6e.jsonl", "F-1.jsonl", "F-2.jsonl"} {
		for i, cc := range loadCapture(t, name) {
			t.Run(name+"/conn"+string(rune('1'+i)), func(t *testing.T) { replay(t, cc) })
		}
	}
}

func replay(t *testing.T, cc *capConn) {
	// Every captured client frame is something the codec accepts under the read limit that is in force at that point.
	limit := uint32(hvaccess.NativeLimitReadLimitBeforeAuthBytes)
	for i, f := range cc.c2s {
		if _, err := ReadPacket(bytes.NewReader(f), limit); err != nil {
			t.Fatalf("captured client frame %d (type %#x, %d bytes): %v", i, ctrlType(f), len(f), err)
		}
		if ctrlType(f) == hvaccess.PktTypeChannelCreate {
			limit = hvaccess.NativeLimitReadLimitOpenBytes
		}
	}

	s := newFakeSession()
	s.idle = 0
	b, relay := okBroker(s)
	_, srv := newServer(t, fastCfg(b))
	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()
	rt := rdgMethod{http.DefaultTransport.(*http.Transport).Clone()}
	ws, _, err := websocket.Dial(ctx, srv.URL+hvaccess.GatewayPath, &websocket.DialOptions{ //nolint:bodyclose // a WebSocket upgrade response has no body to close
		HTTPClient: &http.Client{Transport: rt}, HTTPHeader: headersOf(cc.head), CompressionMode: websocket.CompressionDisabled,
	})
	if err != nil {
		t.Fatalf("the capture's upgrade request was refused: %v", err)
	}
	ws.SetReadLimit(1 << 20)
	defer func() { _ = ws.CloseNow() }()
	c := &client{t: t, c: ws}

	var relayEnd io.ReadWriter
	var toTarget syncBuf
	var wantToTarget bytes.Buffer
	var closeFrame []byte
	srvIdx := 0 // next captured server control packet to compare against
	nextCtrl := func() []byte {
		for srvIdx < len(cc.s2c) {
			p := cc.s2c[srvIdx]
			srvIdx++
			if ctrlType(p) != hvaccess.PktTypeData {
				return p
			}
		}
		return nil
	}
	for _, f := range cc.c2s {
		switch typ := ctrlType(f); typ {
		case hvaccess.PktTypeTunnelCreate:
			p, _ := DecodePacket(f)
			tc := p.(TunnelCreate)
			c.send(cTunnelCreate(tc.Caps, tc.Fields, cookieOf(testToken)))
		case hvaccess.PktTypeData:
			c.send(f)
			wantToTarget.Write(payloadOf(t, f))
			continue
		case hvaccess.PktTypeCloseChannel:
			closeFrame = f // the client closes last, after the data both ways
			continue
		default:
			c.send(f)
		}
		// One answer per request for the control packets that have one.
		var want []byte
		switch ctrlType(f) {
		case hvaccess.PktTypeHandshakeRequest, hvaccess.PktTypeTunnelCreate, hvaccess.PktTypeTunnelAuth, hvaccess.PktTypeChannelCreate:
			want = nextCtrl()
		}
		if want == nil {
			continue
		}
		got := c.recv()
		if uint32(got.typ) != ctrlType(want) {
			t.Fatalf("answer to %#x: type %#x, the stock gateway sent %#x", ctrlType(f), got.typ, ctrlType(want))
		}
		switch ctrlType(want) {
		case hvaccess.PktTypeTunnelAuthResponse:
			// The stock gateway always sends the idle timeout; we send it when the client offered the capability (FreeRDP's
			// 0x0d does not). The error code and the redirection flags are what must agree.
			if got.u32(8) != 0 || got.u32(16) != binary.LittleEndian.Uint32(want[16:]) ||
				(len(got.raw) != len(want) && len(got.raw) != 20) || (len(got.raw) == len(want) && !bytes.Equal(got.raw, want)) {
				t.Fatalf("auth response differs: ours % x theirs % x", got.raw, want)
			}
		case hvaccess.PktTypeHandshakeResponse, hvaccess.PktTypeChannelResponse:
			if !bytes.Equal(got.raw, want) {
				t.Fatalf("type %#x differs from the stock gateway's:\n ours % x\n theirs % x", got.typ, got.raw, want)
			}
		case hvaccess.PktTypeTunnelResponse:
			if len(got.raw) != len(want) || got.u16(14) != binary.LittleEndian.Uint16(want[14:]) || got.u32(10) != 0 {
				t.Fatalf("tunnel response differs: ours % x theirs % x", got.raw, want)
			}
		}
		if ctrlType(f) == hvaccess.PktTypeChannelCreate {
			rc := <-relay
			relayEnd = rc
			go func() { _, _ = io.Copy(&toTarget, rc) }()
		}
	}

	if relayEnd == nil {
		// A capture that stops before the channel opens (it has no data to compare).
		return
	}
	// Target to client: the captured server DATA packets, written to the relay's end in order.
	var wantToClient, gotToClient bytes.Buffer
	for _, p := range cc.s2c {
		if ctrlType(p) == hvaccess.PktTypeData {
			wantToClient.Write(payloadOf(t, p))
		}
	}
	go func() {
		for _, p := range cc.s2c {
			if ctrlType(p) == hvaccess.PktTypeData {
				if _, err := relayEnd.Write(payloadOf(t, p)); err != nil {
					return
				}
			}
		}
	}()
	for gotToClient.Len() < wantToClient.Len() {
		p := c.expectType(hvaccess.PktTypeData)
		gotToClient.Write(payloadOf(t, p.raw))
	}
	if !bytes.Equal(gotToClient.Bytes(), wantToClient.Bytes()) {
		t.Fatal("the bytes for the client changed on the way")
	}
	// Client to target: wait for what was sent, then end.
	waitFor(t, func() bool { return toTarget.Len() >= wantToTarget.Len() })
	if closeFrame != nil {
		c.send(closeFrame)
		want := nextCtrl()
		got := c.recv()
		// The spec's 12 bytes (2.2.10.23); the stock gateway sends 20.
		if want == nil || uint32(got.typ) != ctrlType(want) || len(got.raw) != 12 || got.u32(8) != 0 {
			t.Fatalf("close response % x (the stock gateway sent % x)", got.raw, want)
		}
		if got := s.waitClosed(t); got.Reason != "client_closed" {
			t.Fatalf("closed as %s", got.Reason)
		}
	}
	_ = ws.CloseNow()
	if wantToTarget.Len() > 0 && !bytes.Equal(toTarget.Bytes()[:wantToTarget.Len()], wantToTarget.Bytes()) {
		t.Fatal("the bytes for the target changed on the way")
	}
}

// syncBuf is a buffer the copy goroutine writes while the test reads it.
type syncBuf struct {
	mu sync.Mutex
	b  bytes.Buffer
}

func (s *syncBuf) Write(p []byte) (int, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Write(p)
}

func (s *syncBuf) Len() int {
	s.mu.Lock()
	defer s.mu.Unlock()
	return s.b.Len()
}

func (s *syncBuf) Bytes() []byte {
	s.mu.Lock()
	defer s.mu.Unlock()
	return append([]byte(nil), s.b.Bytes()...)
}

func waitFor(t *testing.T, f func() bool) {
	t.Helper()
	deadline := time.Now().Add(10 * time.Second)
	for !f() {
		if time.Now().After(deadline) {
			t.Fatal("timed out")
		}
		time.Sleep(5 * time.Millisecond)
	}
}
