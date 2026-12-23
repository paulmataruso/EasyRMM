package help

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"io"
	"log/slog"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Server is the calls of package client that Get help uses.
type Server interface {
	HelpState(ctx context.Context) (*agentproto.HelpState, error)
	HelpSubmit(ctx context.Context, in agentproto.HelpSubmit) (*agentproto.HelpSubmitAnswer, error)
	HelpAnswer(ctx context.Context, in agentproto.HelpConnectAnswer) error
}

// Who is a tray's user and session, as Windows says.
type Who struct {
	User    string
	Session int
}

// Timing of the broker.
const (
	// callWithin bounds one call to the server.
	callWithin = 90 * time.Second
	// trayWithin is how long a user's tray may take to ask after a connect
	// question arrives before the service answers that nobody is there.
	trayWithin = 30 * time.Second
	// submitEvery is the least time between two submits from a session.
	submitEvery = 5 * time.Second
	// refreshEvery is how often the state is read again while a request is
	// open, in case a heartbeat's revision was missed.
	refreshEvery = 5 * time.Minute
)

// Broker keeps what the server said and serves the trays.
type Broker struct {
	Server Server
	Log    *slog.Logger
	// Now and After are replaced by tests.
	Now   func() time.Time
	After func(time.Duration, func())

	mu       sync.Mutex
	state    agentproto.HelpState
	revision string
	fetched  time.Time
	fetching bool
	// seen is when each user's tray last asked, asked when each connect
	// question arrived, answered the questions already answered.
	seen       map[string]time.Time
	asked      map[string]time.Time
	answered   map[string]bool
	submitting map[int]bool
	lastSubmit map[int]time.Time
}

// New returns a Broker.
func New(server Server, log *slog.Logger) *Broker {
	return &Broker{
		Server: server, Log: log, Now: time.Now, After: func(d time.Duration, f func()) { time.AfterFunc(d, f) },
		seen: map[string]time.Time{}, asked: map[string]time.Time{}, answered: map[string]bool{},
		submitting: map[int]bool{}, lastSubmit: map[int]time.Time{},
	}
}

func key(user string) string { return strings.ToLower(user) }

// Answered takes what a heartbeat's answer says of Get help. Nil means the
// server could not tell, and nothing changes.
func (b *Broker) Answered(ctx context.Context, p *agentproto.HelpPolicy) {
	if p == nil {
		return
	}
	b.mu.Lock()
	defer b.mu.Unlock()
	if !p.Enabled {
		b.state, b.revision = agentproto.HelpState{}, ""
		return
	}
	if p.Revision == b.revision && (len(b.state.Requests) == 0 || b.Now().Sub(b.fetched) < refreshEvery) {
		return
	}
	if b.fetching {
		return
	}
	b.fetching = true
	go b.fetch(context.WithoutCancel(ctx), p.Revision)
}

// fetch reads the state. The revision is kept only when it was read, so that
// a failure is tried again with the next heartbeat.
func (b *Broker) fetch(ctx context.Context, revision string) {
	ctx, cancel := context.WithTimeout(ctx, callWithin)
	defer cancel()
	st, err := b.Server.HelpState(ctx)
	b.mu.Lock()
	defer b.mu.Unlock()
	b.fetching = false
	if err != nil {
		b.Log.Warn("reading the Get help state failed", "error", err)
		return
	}
	b.state, b.revision, b.fetched = *st, revision, b.Now()
	open := map[string]bool{}
	for _, c := range st.Connects {
		open[c.ID] = true
		if _, known := b.asked[c.ID]; known {
			continue
		}
		b.asked[c.ID] = b.Now()
		b.After(trayWithin, func() { b.nobodyThere(c) })
	}
	for id := range b.asked {
		if !open[id] {
			delete(b.asked, id)
			delete(b.answered, id)
		}
	}
}

// nobodyThere tells the server that a question reached no tray.
func (b *Broker) nobodyThere(c agentproto.HelpConnectAsk) {
	b.mu.Lock()
	since, open := b.asked[c.ID]
	gone := open && !b.answered[c.ID] && b.seen[key(c.User)].Before(since)
	if gone {
		b.answered[c.ID] = true
	}
	b.mu.Unlock()
	if !gone {
		return
	}
	ctx, cancel := context.WithTimeout(context.Background(), callWithin)
	defer cancel()
	if err := b.Server.HelpAnswer(ctx, agentproto.HelpConnectAnswer{ID: c.ID, Answer: agentproto.HelpUnavailable, User: c.User}); err != nil {
		b.Log.Warn("answering a connect question failed", "error", err)
	}
}

// view is the state as one user's tray may see it: their own requests and
// the questions put to them, nobody else's.
func (b *Broker) view(who Who, logoHash string) *State {
	b.mu.Lock()
	defer b.mu.Unlock()
	b.seen[key(who.User)] = b.Now()
	s := b.state
	if !s.Enabled {
		return &State{}
	}
	out := &State{Enabled: true, Label: s.Label, Organization: s.Organization, Title: s.Title, ScreenshotDays: s.ScreenshotDays}
	if s.Logo != "" {
		sum := sha256.Sum256([]byte(s.Logo))
		out.LogoHash = hex.EncodeToString(sum[:8])
		if out.LogoHash != logoHash {
			out.Logo = s.Logo
		}
	}
	for _, r := range s.Requests {
		if strings.EqualFold(r.User, who.User) {
			out.Requests = append(out.Requests, r)
		}
	}
	now := b.Now()
	for _, c := range s.Connects {
		if strings.EqualFold(c.User, who.User) && !b.answered[c.ID] && now.Before(c.ExpiresAt) {
			out.Connect = &c
			break
		}
	}
	return out
}

// refusal is a sentence for the person about a call that failed: the
// server's own when it gave one.
func refusal(err error) string {
	var said interface{ Said() string }
	if errors.As(err, &said) && said.Said() != "" {
		return said.Said()
	}
	return "It could not be sent. Check the computer is connected, then try again."
}

func failed(text string) Message { return Message{Type: TypeError, Error: text} }

// handle answers one message of one tray.
func (b *Broker) handle(ctx context.Context, who Who, m Message) Message {
	switch m.Type {
	case TypeState:
		return Message{Type: TypeState, State: b.view(who, m.LogoHash)}
	case TypeSubmit:
		return b.submit(ctx, who, m)
	case TypeAnswer:
		return b.answer(ctx, who, m)
	}
	return failed("That is not something Get help does.")
}

func (b *Broker) submit(ctx context.Context, who Who, m Message) Message {
	b.mu.Lock()
	busy := b.submitting[who.Session] || b.Now().Sub(b.lastSubmit[who.Session]) < submitEvery
	enabled := b.state.Enabled
	if !busy && enabled {
		b.submitting[who.Session] = true
	}
	b.mu.Unlock()
	switch {
	case !enabled:
		return failed("Get help is not turned on for this computer.")
	case busy:
		return failed("Please wait a moment before sending again.")
	}
	ctx, cancel := context.WithTimeout(ctx, callWithin)
	defer cancel()
	var out *agentproto.HelpSubmitAnswer
	var err error
	if len([]rune(m.Text)) > agentproto.MaxHelpText || len(m.Screenshots) > agentproto.MaxHelpShots {
		err = errFrame
	} else {
		out, err = b.Server.HelpSubmit(ctx, agentproto.HelpSubmit{ID: m.ID, User: who.User, Session: who.Session, Text: m.Text, Screenshots: m.Screenshots})
	}
	b.mu.Lock()
	b.submitting[who.Session] = false
	if err == nil {
		b.lastSubmit[who.Session] = b.Now()
		// The next heartbeat reads the state again.
		b.revision = ""
	}
	b.mu.Unlock()
	if err != nil {
		b.Log.Warn("sending a help request failed", "error", err)
		return failed(refusal(err))
	}
	return Message{Type: TypeSubmitted, Reference: out.Reference}
}

// answer carries a person's Allow or Not now, only for a question put to
// that user.
func (b *Broker) answer(ctx context.Context, who Who, m Message) Message {
	if m.Answer != agentproto.HelpAllow && m.Answer != agentproto.HelpRefuse {
		return failed("Answer Allow or Not now.")
	}
	b.mu.Lock()
	ok := false
	for _, c := range b.state.Connects {
		if c.ID == m.AskID && strings.EqualFold(c.User, who.User) && !b.answered[c.ID] && b.Now().Before(c.ExpiresAt) {
			ok = true
			b.answered[c.ID] = true
		}
	}
	b.mu.Unlock()
	if !ok {
		return failed("That question is no longer open.")
	}
	ctx, cancel := context.WithTimeout(ctx, callWithin)
	defer cancel()
	if err := b.Server.HelpAnswer(ctx, agentproto.HelpConnectAnswer{ID: m.AskID, Answer: m.Answer, User: who.User}); err != nil {
		b.Log.Warn("answering a connect question failed", "error", err)
		return failed(refusal(err))
	}
	return Message{Type: TypeOK}
}

// Serve answers one tray until it goes, sends something that is not a frame,
// or ctx ends.
func (b *Broker) Serve(ctx context.Context, conn io.ReadWriteCloser, who Who) {
	stop := context.AfterFunc(ctx, func() { _ = conn.Close() })
	defer func() {
		stop()
		_ = conn.Close()
	}()
	for {
		m, err := readFrame(conn)
		if err != nil {
			return
		}
		if err := writeFrame(conn, b.handle(ctx, who, m)); err != nil {
			return
		}
	}
}

// The connections the service keeps.
const (
	maxConnections = 64
	maxPerSession  = 2
)

// slots counts the connections, in all and per session.
type slots struct {
	mu      sync.Mutex
	total   int
	session map[int]int
}

func (s *slots) take(session int) bool {
	s.mu.Lock()
	defer s.mu.Unlock()
	if s.session == nil {
		s.session = map[int]int{}
	}
	if s.total >= maxConnections || s.session[session] >= maxPerSession {
		return false
	}
	s.total++
	s.session[session]++
	return true
}

func (s *slots) release(session int) {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.total--
	if s.session[session]--; s.session[session] <= 0 {
		delete(s.session, session)
	}
}
