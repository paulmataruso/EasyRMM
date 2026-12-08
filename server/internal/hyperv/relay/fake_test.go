//go:build integration

package relay

import (
	"net"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/guacproto"
)

// fakeGuacd speaks enough of guacd to be driven by the relay: select, args, connect, ready, then it makes the RDP connection
// to the address it was given (the relay's one-shot listener), tells the control connection what arrives there and sends what
// the control connection asks it to.
type fakeGuacd struct {
	t  *testing.T
	ln net.Listener

	mu       sync.Mutex
	connects []map[string]string
	// fail, when set, is the error instruction's text and status guacd answers connect with instead of ready.
	failMsg    string
	failStatus string
	// errorAfter sends an error instruction on the control connection once the RDP connection is up.
	errorAfterMsg, errorAfterStatus string
	// hello is what guacd's RDP connection sends first; nil is "RDP-HELLO". errorDelay is the wait before errorAfter's error (default 100 ms).
	hello      []byte
	errorDelay time.Duration
	// noRDP makes guacd not connect to the listener at all.
	noRDP bool
	// from is the local address guacd's RDP connection comes from; empty for any.
	from string
	// args is what guacd offers; nil is a full RDP list.
	args []string

	instructions chan guacproto.Instruction // what the control connection received after the handshake
	rdp          chan []byte                // what arrived on the RDP connection
	conns        chan net.Conn
}

var fullArgs = []string{"VERSION_1_5_0", "hostname", "port", "username", "password", "domain", "width", "height", "dpi", "ignore-cert",
	"disable-audio", "enable-printing", "enable-drive", "enable-sftp", "enable-wallpaper", "enable-theming", "enable-full-window-drag",
	"enable-menu-animations", "disable-copy", "disable-paste", "security", "preconnection-blob"}

func newFakeGuacd(t *testing.T) *fakeGuacd {
	t.Helper()
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	g := &fakeGuacd{t: t, ln: ln, instructions: make(chan guacproto.Instruction, 64), rdp: make(chan []byte, 64), conns: make(chan net.Conn, 4)}
	t.Cleanup(func() { _ = ln.Close() })
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			go g.serve(c)
		}
	}()
	return g
}

func (g *fakeGuacd) addr() string { return g.ln.Addr().String() }

func (g *fakeGuacd) lastConnect() map[string]string {
	g.mu.Lock()
	defer g.mu.Unlock()
	if len(g.connects) == 0 {
		return nil
	}
	return g.connects[len(g.connects)-1]
}

func (g *fakeGuacd) serve(c net.Conn) {
	defer c.Close()
	rd := guacproto.NewReader(c)
	in, err := rd.Next()
	if err != nil || in.Opcode != "select" {
		return
	}
	g.mu.Lock()
	args := g.args
	g.mu.Unlock()
	if args == nil {
		args = fullArgs
	}
	_, _ = c.Write(guacproto.Encode("args", args...))
	var conn guacproto.Instruction
	for {
		in, err = rd.Next()
		if err != nil {
			return
		}
		if in.Opcode == "connect" {
			conn = in
			break
		}
	}
	vals := map[string]string{}
	for i, name := range args {
		if i < len(conn.Args) {
			vals[name] = conn.Args[i]
		}
	}
	g.mu.Lock()
	g.connects = append(g.connects, vals)
	failMsg, failStatus, noRDP, from := g.failMsg, g.failStatus, g.noRDP, g.from
	errMsg, errStatus := g.errorAfterMsg, g.errorAfterStatus
	hello, errDelay := g.hello, g.errorDelay
	g.mu.Unlock()
	if failMsg != "" {
		_, _ = c.Write(guacproto.Encode("error", failMsg, failStatus))
		return
	}
	_, _ = c.Write(guacproto.Encode("ready", "$fake-"+uuid.NewString()))
	var raw net.Conn
	if !noRDP {
		d := net.Dialer{Timeout: 3 * time.Second}
		if from != "" {
			d.LocalAddr = &net.TCPAddr{IP: net.ParseIP(from)}
		}
		raw, err = d.Dial("tcp", net.JoinHostPort(vals["hostname"], vals["port"]))
		if err != nil {
			g.t.Logf("fake guacd: RDP connection: %v", err)
			return
		}
		defer raw.Close()
		g.conns <- raw
		if hello == nil {
			hello = []byte("RDP-HELLO")
		}
		_, _ = raw.Write(hello)
		go func() {
			buf := make([]byte, 4096)
			for {
				n, err := raw.Read(buf)
				if n > 0 {
					g.rdp <- append([]byte(nil), buf[:n]...)
					_, _ = c.Write(guacproto.Encode("log", string(buf[:n])))
				}
				if err != nil {
					return
				}
			}
		}()
	}
	if errMsg != "" {
		if errDelay == 0 {
			errDelay = 100 * time.Millisecond
		}
		time.Sleep(errDelay)
		_, _ = c.Write(guacproto.Encode("error", errMsg, errStatus))
	}
	for {
		in, err := rd.Next()
		if err != nil {
			return
		}
		g.instructions <- in
	}
}

func recvWithin[T any](t *testing.T, ch <-chan T, what string) T {
	t.Helper()
	select {
	case v := <-ch:
		return v
	case <-time.After(5 * time.Second):
		t.Fatalf("timed out waiting for %s", what)
		panic("unreachable")
	}
}

func noneWithin[T any](t *testing.T, ch <-chan T, d time.Duration, what string) {
	t.Helper()
	select {
	case v := <-ch:
		t.Fatalf("got %s: %v", what, v)
	case <-time.After(d):
	}
}
