package help

import (
	"bytes"
	"context"
	"encoding/binary"
	"errors"
	"io"
	"log/slog"
	"net"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

type fakeServer struct {
	mu      sync.Mutex
	state   agentproto.HelpState
	err     error
	reads   int
	sent    []agentproto.HelpSubmit
	answers []agentproto.HelpConnectAnswer
}

func (f *fakeServer) HelpState(context.Context) (*agentproto.HelpState, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.reads++
	s := f.state
	return &s, f.err
}

func (f *fakeServer) HelpSubmit(_ context.Context, in agentproto.HelpSubmit) (*agentproto.HelpSubmitAnswer, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.err != nil {
		return nil, f.err
	}
	f.sent = append(f.sent, in)
	return &agentproto.HelpSubmitAnswer{Reference: "H-7"}, nil
}

func (f *fakeServer) HelpAnswer(_ context.Context, in agentproto.HelpConnectAnswer) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.answers = append(f.answers, in)
	return f.err
}

func (f *fakeServer) read() int { f.mu.Lock(); defer f.mu.Unlock(); return f.reads }

var anna = Who{User: `ACME\anna`, Session: 2}

type rig struct {
	b     *Broker
	s     *fakeServer
	now   time.Time
	later []func()
}

func newRig(t *testing.T) *rig {
	t.Helper()
	r := &rig{s: &fakeServer{}, now: time.Date(2026, 12, 23, 10, 0, 0, 0, time.UTC)}
	r.b = New(r.s, slog.New(slog.NewTextHandler(io.Discard, nil)))
	r.b.Now = func() time.Time { return r.now }
	r.b.After = func(_ time.Duration, f func()) { r.later = append(r.later, f) }
	return r
}

// load has a heartbeat bring the server's state.
func (r *rig) load(t *testing.T, st agentproto.HelpState, revision string) {
	t.Helper()
	r.s.mu.Lock()
	r.s.state = st
	r.s.mu.Unlock()
	r.b.Answered(context.Background(), &agentproto.HelpPolicy{Enabled: true, Revision: revision})
	deadline := time.Now().Add(5 * time.Second)
	for {
		r.b.mu.Lock()
		done := !r.b.fetching && r.b.revision == revision
		r.b.mu.Unlock()
		if done {
			return
		}
		if time.Now().After(deadline) {
			t.Fatal("the state was not read")
		}
		time.Sleep(time.Millisecond)
	}
}

func (r *rig) do(who Who, m Message) Message { return r.b.handle(context.Background(), who, m) }

func state(connect bool, now time.Time) agentproto.HelpState {
	st := agentproto.HelpState{Enabled: true, Label: "Get help", Logo: "aGk=", Requests: []agentproto.HelpRequestStatus{
		{ID: "1", User: `acme\ANNA`, State: "open"}, {ID: "2", User: `ACME\bob`, State: "open"},
	}}
	if connect {
		st.Connects = []agentproto.HelpConnectAsk{{ID: "ask", User: `ACME\anna`, Technician: "Tina", ExpiresAt: now.Add(2 * time.Minute)}}
	}
	return st
}

func TestATrayOnlySeesItsUsersRequests(t *testing.T) {
	r := newRig(t)
	if got := r.do(anna, Message{Type: TypeState}); got.State.Enabled {
		t.Fatal("on before the server said so")
	}
	r.load(t, state(true, r.now), "a")
	got := r.do(anna, Message{Type: TypeState}).State
	if len(got.Requests) != 1 || got.Requests[0].ID != "1" || got.Connect == nil || got.Logo != "aGk=" {
		t.Fatalf("anna sees %+v", got)
	}
	if again := r.do(anna, Message{Type: TypeState, LogoHash: got.LogoHash}).State; again.Logo != "" {
		t.Fatal("the logo was sent again")
	}
	bob := r.do(Who{User: `ACME\bob`, Session: 3}, Message{Type: TypeState}).State
	if len(bob.Requests) != 1 || bob.Requests[0].ID != "2" || bob.Connect != nil {
		t.Fatalf("bob sees %+v", bob)
	}
	// The same revision with nothing new is not read again until it is old.
	n := r.s.read()
	r.b.Answered(context.Background(), &agentproto.HelpPolicy{Enabled: true, Revision: "a"})
	r.b.Answered(context.Background(), nil)
	if r.s.read() != n {
		t.Fatal("read again")
	}
	r.b.Answered(context.Background(), &agentproto.HelpPolicy{})
	if r.do(anna, Message{Type: TypeState}).State.Enabled {
		t.Fatal("still on after it was turned off")
	}
}

func TestSubmit(t *testing.T) {
	r := newRig(t)
	send := func(who Who) Message { return r.do(who, Message{Type: TypeSubmit, ID: "x", Text: "help"}) }
	if got := send(anna); got.Type != TypeError {
		t.Fatal("sent while off")
	}
	r.load(t, state(false, r.now), "a")
	if got := send(anna); got.Type != TypeSubmitted || got.Reference != "H-7" {
		t.Fatalf("%+v", got)
	}
	if r.s.sent[0].User != `ACME\anna` || r.s.sent[0].Session != 2 {
		t.Fatalf("who: %+v", r.s.sent[0])
	}
	if got := send(anna); got.Type != TypeError {
		t.Fatal("two at once from a session")
	}
	r.now = r.now.Add(submitEvery)
	if got := r.do(anna, Message{Type: TypeSubmit, Text: strings.Repeat("a", agentproto.MaxHelpText+1)}); got.Type != TypeError {
		t.Fatal("too long a text was sent")
	}
	// The server's refusal is shown as it said it; anything else is not.
	r.s.err = &client.Error{Status: 429, Code: "help_too_many", Message: "Wait a few minutes."}
	if got := send(anna); got.Error != "Wait a few minutes." {
		t.Fatalf("%q", got.Error)
	}
	r.s.err = errors.New("dial tcp 10.0.0.1: refused")
	if got := send(anna); got.Type != TypeError || strings.Contains(got.Error, "10.0.0.1") {
		t.Fatalf("%q", got.Error)
	}
}

func TestAllowIsOnlyTheAskedUsers(t *testing.T) {
	r := newRig(t)
	r.load(t, state(true, r.now), "a")
	allow := func(who Who, answer string) string {
		return r.do(who, Message{Type: TypeAnswer, AskID: "ask", Answer: answer}).Type
	}
	if allow(Who{User: `ACME\bob`}, "allow") != TypeError || allow(anna, "sure") != TypeError {
		t.Fatal("taken from the wrong user or with a wrong answer")
	}
	if allow(anna, "allow") != TypeOK || allow(anna, "refuse") != TypeError {
		t.Fatal("answered other than once")
	}
	if len(r.s.answers) != 1 || r.s.answers[0].Answer != "allow" || r.s.answers[0].User != `ACME\anna` {
		t.Fatalf("%+v", r.s.answers)
	}
	for _, f := range r.later {
		f()
	}
	if len(r.s.answers) != 1 {
		t.Fatal("answered again as unavailable")
	}
}

func TestAQuestionWithNoTrayIsAnsweredUnavailable(t *testing.T) {
	r := newRig(t)
	r.load(t, state(true, r.now), "a")
	r.later[0]()
	if len(r.s.answers) != 1 || r.s.answers[0].Answer != agentproto.HelpUnavailable {
		t.Fatalf("%+v", r.s.answers)
	}
	// A tray that asked since keeps the question.
	r = newRig(t)
	r.load(t, state(true, r.now), "a")
	r.now = r.now.Add(time.Second)
	r.do(anna, Message{Type: TypeState})
	r.later[0]()
	if len(r.s.answers) != 0 {
		t.Fatal("answered for a tray that is there")
	}
}

func frame(body string) []byte {
	b := binary.LittleEndian.AppendUint32(nil, uint32(len(body)))
	return append(b, body...)
}

func TestFrames(t *testing.T) {
	for name, in := range map[string][]byte{
		"empty":           {},
		"short head":      {1, 0},
		"zero length":     {0, 0, 0, 0},
		"huge length":     {0xff, 0xff, 0xff, 0x7f},
		"cut short":       append(binary.LittleEndian.AppendUint32(nil, 100), "{}"...),
		"not json":        frame("nope"),
		"big but no send": frame(`{"type":"state","text":"` + strings.Repeat("a", MaxSmallFrame) + `"}`),
	} {
		if _, err := readFrame(bytes.NewReader(in)); err == nil {
			t.Errorf("%s was read", name)
		}
	}
	if m, err := readFrame(bytes.NewReader(frame(`{"type":"submit","text":"` + strings.Repeat("a", MaxSmallFrame) + `"}`))); err != nil || m.Type != TypeSubmit {
		t.Fatal("a big submit was refused", err)
	}
}

func FuzzReadFrame(f *testing.F) {
	f.Add(frame(`{"type":"state"}`))
	f.Fuzz(func(_ *testing.T, b []byte) { _, _ = readFrame(bytes.NewReader(b)) })
}

func TestServeAnswersEachFrameAndStops(t *testing.T) {
	r := newRig(t)
	here, there := net.Pipe()
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { r.b.Serve(ctx, there, anna); close(done) }()
	for range 2 {
		if err := writeFrame(here, Message{Type: TypeState}); err != nil {
			t.Fatal(err)
		}
		m, err := readFrame(here)
		if err != nil || m.Type != TypeState {
			t.Fatal(m, err)
		}
	}
	if err := writeFrame(here, Message{Type: "shell"}); err != nil {
		t.Fatal(err)
	}
	if m, _ := readFrame(here); m.Type != TypeError {
		t.Fatal("an unknown type was taken")
	}
	cancel()
	select {
	case <-done:
	case <-time.After(5 * time.Second):
		t.Fatal("Serve did not stop")
	}
}

func TestSlots(t *testing.T) {
	var s slots
	first, second, third := s.take(1), s.take(1), s.take(1)
	if !first || !second || third {
		t.Fatal("two a session")
	}
	s.release(1)
	if !s.take(1) {
		t.Fatal("not given back")
	}
	for i := 2; i < 100; i++ {
		s.take(i)
	}
	if s.total != maxConnections {
		t.Fatal(s.total)
	}
}
