package remote

import (
	"context"
	"net"
	"net/http"
	"sync"
	"testing"
)

// The agent's desktop relay is counted from its dial to MeshCentral until
// the connection closes; other relays and unnamed ones are not.
func TestDesktopRelaysAreCountedPerDeviceUntilClosed(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = ln.Close() }()
	go func() {
		for {
			c, err := ln.Accept()
			if err != nil {
				return
			}
			defer func() { _ = c.Close() }()
		}
	}()
	g := newTestGateway(t, "http://"+ln.Addr().String(), false)
	var mu sync.Mutex
	var told []string
	g.OnDesktopChange(func(node string) {
		mu.Lock()
		told = append(told, node)
		mu.Unlock()
	})
	dial := g.relayProxy.Transport.(*http.Transport).DialContext
	open := func(node any) net.Conn {
		ctx := context.Background()
		if node != nil {
			ctx = context.WithValue(ctx, agentDesktopKey{}, node)
		}
		c, err := dial(ctx, "tcp", ln.Addr().String())
		if err != nil {
			t.Fatal(err)
		}
		return c
	}
	const a, b = "node//aaa", "node//bbb"
	c1, c2, c3 := open(a), open(a), open(b)
	other := open(nil)  // not a desktop relay
	unnamed := open("") // a desktop relay MeshCentral did not name
	if g.DesktopSessions(a) != 2 || g.DesktopSessions(b) != 1 || g.DesktopSessions("node//none") != 0 {
		t.Fatalf("counts %d %d", g.DesktopSessions(a), g.DesktopSessions(b))
	}
	_ = c1.Close()
	_ = c1.Close() // a second close counts nothing
	if g.DesktopSessions(a) != 1 {
		t.Fatalf("after one close: %d", g.DesktopSessions(a))
	}
	_ = c2.Close()
	_ = c3.Close()
	_ = other.Close()
	_ = unnamed.Close()
	if g.DesktopSessions(a) != 0 || g.DesktopSessions(b) != 0 {
		t.Fatal("not zero after every close")
	}
	g.mu.Lock()
	left := len(g.desktops)
	g.mu.Unlock()
	if left != 0 {
		t.Fatalf("%d empty counters kept", left)
	}
	mu.Lock()
	defer mu.Unlock()
	// Three opens and three closes, one per counted relay.
	if len(told) != 6 {
		t.Fatalf("told %v", told)
	}
}
