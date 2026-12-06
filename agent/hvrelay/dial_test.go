package hvrelay

import (
	"context"
	"net"
	"net/netip"
	"testing"
	"time"
)

// The one dial: a literal address and port, optionally from a local address; the connection reaches exactly that listener
// (a test-only loopback listener; the package itself never listens).
func TestDialLiteral(t *testing.T) {
	ln, err := net.Listen("tcp", "127.0.0.1:0")
	if err != nil {
		t.Skip("no loopback")
	}
	defer ln.Close()
	got := make(chan string, 1)
	go func() {
		c, err := ln.Accept()
		if err != nil {
			return
		}
		defer c.Close()
		got <- c.RemoteAddr().String()
	}()
	to := netip.MustParseAddrPort(ln.Addr().String())
	ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
	defer cancel()
	c, err := dialLiteral(ctx, netip.MustParseAddr("127.0.0.1"), "", to)
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	select {
	case r := <-got:
		if ra, ok := addrOf(c.RemoteAddr()); !ok || ra != to.Addr() || r == "" {
			t.Fatal(r)
		}
	case <-ctx.Done():
		t.Fatal("no connection")
	}
	// Nothing listens there any more: the dial fails, it does not look elsewhere.
	_ = ln.Close()
	if _, err := dialLiteral(ctx, netip.Addr{}, "", to); err == nil {
		t.Fatal("dialled a closed port")
	}
	// A name is not an address: a zone-less non-address cannot be built into an AddrPort at all.
	if _, err := netip.ParseAddrPort("localhost:3389"); err == nil {
		t.Fatal("a name parsed as an address")
	}
}

func TestOtherHostRefusesEverything(t *testing.T) {
	h := NewWindowsHost()
	if _, err := h.Snapshot(context.Background(), winVM); err == nil {
		t.Skip("this is a Windows host")
	}
	h.Resolve(context.Background(), netip.MustParseAddr("10.0.0.1"), netip.MustParseAddr("10.0.0.2"))
	if _, err := h.Neighbors(context.Background()); err == nil {
		t.Fatal("neighbours read off Windows")
	}
}

func TestSmallHelpers(t *testing.T) {
	if pathOf("wss://h/api/x") != "/api/x" || pathOf("/api/x") != "/api/x" || pathOf("wss://h") != "" {
		t.Fatal("pathOf")
	}
	if _, ok := addrOf(&net.UnixAddr{Name: "x", Net: "unix"}); ok {
		t.Fatal("a Unix address")
	}
	if closeReasonFrom("nonsense") != "operator_ended" || closeReasonFrom("idle") != "idle" {
		t.Fatal("closeReasonFrom")
	}
}
