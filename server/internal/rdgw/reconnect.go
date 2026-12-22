package rdgw

import (
	"context"
	"errors"
	"slices"
	"sync"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

// The rules of a reconnect (ADR-0107, "Reconnect"). A file's token opens one tunnel. When that tunnel's connection is lost, the
// same token may open another one, which is a session of its own, so long as:
//
//   - no tunnel of the token is live (a live one is probed first, and dropped only when its client does not answer);
//   - the lost tunnel ended less than Window ago, for one of hvaccess.ReconnectCloseReasons;
//   - the token has reconnected fewer than Max times, and its first connection is within the longest time of a session;
//   - the caller's check, which reads the person's rights and the target again, passes.
//
// Any other end, and any refusal by the check, spends the token for good.

// TicketHash is the SHA-256 of a gateway token.
type TicketHash = [32]byte

// ReconnectPolicy bounds a token's reconnects. A zero field takes the contract's value.
type ReconnectPolicy struct {
	Window time.Duration
	Max    int
	// Remember is how long a spent token is still told apart from an unknown one. It is never shorter than Window.
	Remember time.Duration
}

// ErrNoTicket says the token never opened a tunnel here: it is redeemed the ordinary way.
var ErrNoTicket = errors.New("rdgw: the token has opened no tunnel")

// The reasons of a ReconnectRefused.
const (
	ReconnectTunnelOpen   = "tunnel_open"
	ReconnectSpent        = "ended"
	ReconnectWindowPassed = "window_passed"
	ReconnectCapReached   = "cap_reached"
	ReconnectTimeUp       = "session_time_up"
)

// ReconnectRefused is a token that opened a tunnel before and may not open another now.
type ReconnectRefused struct {
	Why string
	// Session is the token's latest session.
	Session uuid.UUID
}

func (e *ReconnectRefused) Error() string { return "rdgw: no reconnect: " + e.Why }

// Previous is what a reconnect's check is told about the tunnel before it.
type Previous[T any] struct {
	Session uuid.UUID
	// Reason is why that tunnel ended.
	Reason string
	// Number counts this reconnect, from 1.
	Number int
	Data   T
}

type ticket[T any] struct {
	data  T
	until time.Time // no reconnect after this

	session uuid.UUID
	live    bool
	done    chan struct{} // closed when the live session ends
	alive   func(context.Context) bool
	drop    func()

	claimed bool // a reconnect is being decided
	spent   bool
	endedAt time.Time
	reason  string
	count   int
}

// Tickets remembers the tokens that opened a tunnel, in memory: a server that restarts has ended every tunnel, and the files
// stop working with it. T is what the broker needs to open the next session of a token.
type Tickets[T any] struct {
	policy ReconnectPolicy
	now    func() time.Time

	mu        sync.Mutex
	byHash    map[TicketHash]*ticket[T]
	bySession map[uuid.UUID]*ticket[T]
}

// NewTickets builds an empty memory of tokens.
func NewTickets[T any](policy ReconnectPolicy, now func() time.Time) *Tickets[T] {
	if policy.Window <= 0 {
		policy.Window = hvaccess.NativeLimitReconnectWindowSeconds * time.Second
	}
	if policy.Max <= 0 {
		policy.Max = hvaccess.NativeLimitReconnectMax
	}
	policy.Remember = max(policy.Remember, policy.Window)
	return &Tickets[T]{policy: policy, now: now, byHash: map[TicketHash]*ticket[T]{}, bySession: map[uuid.UUID]*ticket[T]{}}
}

// Opened records a token's first tunnel. until is the end of the longest time a session of this token may have; a token that
// may not reconnect is remembered as spent from the start of its end.
func (s *Tickets[T]) Opened(hash TicketHash, session uuid.UUID, data T, until time.Time, reconnectable bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	for h, t := range s.byHash {
		if !t.live && !t.claimed && now.Sub(t.endedAt) > s.policy.Remember {
			delete(s.byHash, h)
		}
	}
	if !reconnectable {
		until = time.Time{}
	}
	t := &ticket[T]{data: data, until: until, session: session, live: true, done: make(chan struct{})}
	s.byHash[hash], s.bySession[session] = t, t
}

// Tunnel gives a live session's tunnel: alive asks its client for an answer (and aborts the connection when none comes), and
// drop ends the session as lost. Ended must have been called by the time drop returns, or follow it.
func (s *Tickets[T]) Tunnel(session uuid.UUID, alive func(context.Context) bool, drop func()) {
	s.mu.Lock()
	defer s.mu.Unlock()
	if t := s.bySession[session]; t != nil {
		t.alive, t.drop = alive, drop
	}
}

// Ended records the end of a session. A reason that is not a lost connection spends the token.
func (s *Tickets[T]) Ended(session uuid.UUID, reason string) {
	s.mu.Lock()
	defer s.mu.Unlock()
	t := s.bySession[session]
	if t == nil {
		return
	}
	delete(s.bySession, session)
	t.live, t.endedAt, t.reason, t.alive, t.drop = false, s.now(), reason, nil, nil
	if !slices.Contains(hvaccess.ReconnectCloseReasons, reason) {
		t.spent = true
	}
	close(t.done)
}

// refusal is why a token with no live tunnel may not reconnect now, or "".
func (s *Tickets[T]) refusal(t *ticket[T], now time.Time) string {
	switch {
	case t.spent || t.until.IsZero():
		return ReconnectSpent
	case t.count >= s.policy.Max:
		return ReconnectCapReached
	case !now.Before(t.until):
		return ReconnectTimeUp
	case !t.live && now.Sub(t.endedAt) > s.policy.Window:
		return ReconnectWindowPassed
	}
	return ""
}

// Reconnect decides whether the token may open the session next. A live tunnel that answers keeps the token; one that does not
// is dropped first. check then opens next and reads the rights and the target again; its error spends the token. Only one
// reconnect of a token is decided at a time.
func (s *Tickets[T]) Reconnect(ctx context.Context, hash TicketHash, next uuid.UUID, check func(Previous[T]) error) error {
	s.mu.Lock()
	t := s.byHash[hash]
	if t == nil {
		s.mu.Unlock()
		return ErrNoTicket
	}
	refused := func(why string) error {
		id := t.session
		s.mu.Unlock()
		return &ReconnectRefused{Why: why, Session: id}
	}
	if t.claimed {
		return refused(ReconnectTunnelOpen)
	}
	if why := s.refusal(t, s.now()); why != "" {
		return refused(why)
	}
	t.claimed = true
	defer func() {
		s.mu.Lock()
		t.claimed = false
		s.mu.Unlock()
	}()
	if t.live {
		alive, drop, done := t.alive, t.drop, t.done
		s.mu.Unlock()
		// A tunnel that has not said how to ask it (it is still being set up) counts as answering.
		if alive != nil && !alive(ctx) {
			drop()
			select {
			case <-done:
			case <-ctx.Done():
			}
		}
		s.mu.Lock()
		if t.live {
			return refused(ReconnectTunnelOpen)
		}
		if why := s.refusal(t, s.now()); why != "" {
			return refused(why)
		}
	}
	t.count++
	prev := Previous[T]{Session: t.session, Reason: t.reason, Number: t.count, Data: t.data}
	t.session, t.live, t.done = next, true, make(chan struct{})
	s.bySession[next] = t
	s.mu.Unlock()
	err := check(prev)
	if err != nil {
		s.mu.Lock()
		t.spent = true
		s.mu.Unlock()
		s.Ended(next, "")
	}
	return err
}

// Armed says whether a token whose data matches could reconnect, so the gateway answers its upgrade.
func (s *Tickets[T]) Armed(match func(T) bool) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	now := s.now()
	for _, t := range s.byHash {
		if s.refusal(t, now) == "" && match(t.data) {
			return true
		}
	}
	return false
}

// Spend ends the reconnects of every token whose data matches: something newer took its place.
func (s *Tickets[T]) Spend(match func(T) bool) {
	s.mu.Lock()
	defer s.mu.Unlock()
	for _, t := range s.byHash {
		if match(t.data) {
			t.spent = true
		}
	}
}
