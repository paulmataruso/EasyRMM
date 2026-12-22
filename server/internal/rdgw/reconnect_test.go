package rdgw

import (
	"context"
	"errors"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

type ticketClock struct{ t time.Time }

func (c *ticketClock) now() time.Time       { return c.t }
func (c *ticketClock) pass(d time.Duration) { c.t = c.t.Add(d) }
func passes(Previous[string]) error         { return nil }
func hashFor(b byte) TicketHash             { return TicketHash{b} }
func matches(want string) func(string) bool { return func(d string) bool { return d == want } }

// opened is a memory with one token whose first tunnel is open.
func opened(t *testing.T) (*Tickets[string], *ticketClock, uuid.UUID) {
	t.Helper()
	c := &ticketClock{t: time.Unix(1_000_000, 0)}
	s := NewTickets[string](ReconnectPolicy{}, c.now)
	first := uuid.New()
	s.Opened(hashFor(1), first, "data", c.now().Add(8*time.Hour), true)
	return s, c, first
}

func reconnect(s *Tickets[string], check func(Previous[string]) error) (uuid.UUID, error) {
	next := uuid.New()
	return next, s.Reconnect(context.Background(), hashFor(1), next, check)
}

func wantRefused(t *testing.T, err error, why string) {
	t.Helper()
	var r *ReconnectRefused
	if !errors.As(err, &r) || r.Why != why || r.Error() == "" {
		t.Fatalf("error %v, want refused %q", err, why)
	}
}

func TestReconnectWithinTheWindow(t *testing.T) {
	for _, reason := range hvaccess.ReconnectCloseReasons {
		s, c, first := opened(t)
		s.Ended(first, reason)
		c.pass(hvaccess.NativeLimitReconnectWindowSeconds * time.Second)
		if !s.Armed(matches("data")) || s.Armed(matches("other")) {
			t.Fatal("a lost tunnel arms the gateway for its own client only")
		}
		var got Previous[string]
		if _, err := reconnect(s, func(p Previous[string]) error { got = p; return nil }); err != nil {
			t.Fatal(err)
		}
		if got.Session != first || got.Reason != reason || got.Number != 1 || got.Data != "data" {
			t.Fatalf("%+v", got)
		}
	}
}

func TestReconnectAfterTheWindow(t *testing.T) {
	s, c, first := opened(t)
	s.Ended(first, hvaccess.CloseClientLost)
	c.pass(hvaccess.NativeLimitReconnectWindowSeconds*time.Second + time.Second)
	if s.Armed(matches("data")) {
		t.Error("armed after the window")
	}
	_, err := reconnect(s, passes)
	wantRefused(t, err, ReconnectWindowPassed)
}

func TestReconnectAfterADeliberateEnd(t *testing.T) {
	for _, reason := range []string{hvaccess.CloseClientClosed, hvaccess.CloseOperatorEnded, hvaccess.CloseManageEnded, hvaccess.CloseSessionRevoked,
		hvaccess.CloseRightsRemoved, hvaccess.CloseHardTimeout, hvaccess.CloseAgentStreamClosed, hvaccess.CloseProtocolViolation, ""} {
		s, _, first := opened(t)
		s.Ended(first, reason)
		if s.Armed(matches("data")) {
			t.Errorf("%q: armed", reason)
		}
		_, err := reconnect(s, passes)
		wantRefused(t, err, ReconnectSpent)
	}
}

func TestReconnectAllowsOneLiveTunnel(t *testing.T) {
	s, _, first := opened(t)
	// Still being set up: it has not said how to ask it, so it keeps the token.
	_, err := reconnect(s, passes)
	wantRefused(t, err, ReconnectTunnelOpen)
	s.Tunnel(first, func(context.Context) bool { return true }, func() { t.Error("a live tunnel was dropped") })
	_, err = reconnect(s, passes)
	wantRefused(t, err, ReconnectTunnelOpen)

	// A tunnel that does not answer is dropped, and the token connects again.
	s.Tunnel(first, func(context.Context) bool { return false }, func() { s.Ended(first, hvaccess.CloseClientLost) })
	next, err := reconnect(s, func(p Previous[string]) error {
		// While one reconnect is being decided, another is refused.
		_, e := reconnect(s, passes)
		wantRefused(t, e, ReconnectTunnelOpen)
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	_, err = reconnect(s, passes)
	wantRefused(t, err, ReconnectTunnelOpen)
	// The end of an earlier session says nothing about the new one.
	s.Ended(first, hvaccess.CloseOperatorEnded)
	s.Ended(next, hvaccess.CloseSlowViewer)
	if _, err := reconnect(s, passes); err != nil {
		t.Fatal(err)
	}
}

// A dropped tunnel whose end never comes keeps the token when the caller gives up waiting.
func TestReconnectWaitsForTheDroppedTunnel(t *testing.T) {
	s, _, first := opened(t)
	s.Tunnel(first, func(context.Context) bool { return false }, func() {})
	ctx, cancel := context.WithCancel(context.Background())
	cancel()
	wantRefused(t, s.Reconnect(ctx, hashFor(1), uuid.New(), passes), ReconnectTunnelOpen)
}

func TestReconnectCapAndSessionTime(t *testing.T) {
	s, c, id := opened(t)
	for i := range hvaccess.NativeLimitReconnectMax {
		s.Ended(id, hvaccess.CloseClientLost)
		var err error
		if id, err = reconnect(s, passes); err != nil {
			t.Fatalf("reconnect %d: %v", i+1, err)
		}
	}
	s.Ended(id, hvaccess.CloseClientLost)
	_, err := reconnect(s, passes)
	wantRefused(t, err, ReconnectCapReached)

	s = NewTickets[string](ReconnectPolicy{}, c.now)
	first := uuid.New()
	s.Opened(hashFor(1), first, "data", c.now().Add(time.Minute), true)
	s.Ended(first, hvaccess.CloseClientLost)
	c.pass(time.Minute)
	_, err = reconnect(s, passes)
	wantRefused(t, err, ReconnectTimeUp)
}

// A check that no longer passes (a permission taken away, a VM gone) spends the token.
func TestReconnectRevokedPermission(t *testing.T) {
	s, _, first := opened(t)
	s.Ended(first, hvaccess.CloseClientLost)
	revoked := &Denied{Reason: "rights_removed"}
	_, err := reconnect(s, func(Previous[string]) error { return revoked })
	if !errors.Is(err, error(revoked)) {
		t.Fatal(err)
	}
	_, err = reconnect(s, passes)
	wantRefused(t, err, ReconnectSpent)
}

func TestReconnectUnknownSpentAndForgotten(t *testing.T) {
	s, c, first := opened(t)
	if err := s.Reconnect(context.Background(), hashFor(9), uuid.New(), passes); !errors.Is(err, ErrNoTicket) {
		t.Fatal(err)
	}
	s.Tunnel(uuid.New(), nil, nil)
	s.Spend(matches("data"))
	_, err := reconnect(s, passes)
	wantRefused(t, err, ReconnectSpent)

	// A token that may never reconnect (a temporary account) is remembered as spent, then forgotten.
	other := uuid.New()
	s.Opened(hashFor(2), other, "temp", c.now().Add(time.Hour), false)
	s.Ended(other, hvaccess.CloseClientLost)
	s.Ended(first, hvaccess.CloseClientLost)
	wantRefused(t, s.Reconnect(context.Background(), hashFor(2), uuid.New(), passes), ReconnectSpent)
	c.pass(hvaccess.NativeLimitReconnectWindowSeconds*time.Second + time.Second)
	s.Opened(hashFor(3), uuid.New(), "new", c.now().Add(time.Hour), true)
	if err := s.Reconnect(context.Background(), hashFor(2), uuid.New(), passes); !errors.Is(err, ErrNoTicket) {
		t.Fatal(err)
	}
}

// The gateway's own part: a tunnel whose client answers the ping is live, one whose client does not is dropped as lost.
func TestWatchAsksTheClient(t *testing.T) {
	s := newFakeSession()
	b, relay := okBroker(s)
	cfg := fastCfg(b)
	cfg.ProbeWait = 500 * time.Millisecond
	_, srv := newServer(t, cfg)
	c := dial(t, srv)
	openSession(t, c, relay)
	alive := <-s.watch

	answering := make(chan struct{})
	go func() { defer close(answering); c.recv() }() // a client that reads answers pings
	if !alive(context.Background()) {
		t.Fatal("a client that answers was dropped")
	}
	c.send(cClose())
	<-answering
	if got := s.waitClosed(t); got.Reason != "client_closed" {
		t.Fatalf("%+v", got)
	}

	s2 := newFakeSession()
	b2, relay2 := okBroker(s2)
	cfg.Broker = b2
	_, srv2 := newServer(t, cfg)
	openSession(t, dial(t, srv2), relay2) // and then never reads again
	if (<-s2.watch)(context.Background()) {
		t.Fatal("a client that does not answer was kept")
	}
	if got := s2.waitClosed(t); got.Reason != "client_lost" {
		t.Fatalf("%+v", got)
	}
}
