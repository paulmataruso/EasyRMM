package splash

import (
	"context"
	"image"
	"sync/atomic"
	"testing"
	"time"
)

func waitStep(t *testing.T, m *Machine, s Step) {
	t.Helper()
	for range 500 {
		if m.View().Step == s {
			return
		}
		time.Sleep(5 * time.Millisecond)
	}
	t.Fatalf("never reached step %d, at %d", s, m.View().Step)
}

func TestNewShowsTheDefaultSplash(t *testing.T) {
	v := New().View()
	if v.Title != DefaultTitle || v.Message != DefaultMessage || v.Logo == nil || v.Step != StepStarting || v.Heading == "" {
		t.Fatalf("%+v", v)
	}
	if b := v.Logo.Bounds(); b.Dx() != 128 || b.Dy() != 128 {
		t.Errorf("logo %v", b)
	}
}

func TestSetStepsAndButtons(t *testing.T) {
	m := New()
	for step, want := range map[Step][]string{
		StepConnecting: nil, StepWaiting: {BtnEnd}, StepActive: {BtnEnd}, StepEnding: nil, StepEnded: {BtnClose}, StepError: {BtnClose},
	} {
		m.Set(step, "d")
		v := m.View()
		if v.Step != step || v.Heading == "" || v.Detail != "d" || len(v.Buttons) != len(want) {
			t.Fatalf("step %d: %+v", step, v)
		}
		for i, id := range want {
			if v.Buttons[i].ID != id {
				t.Errorf("step %d button %d: %s", step, i, v.Buttons[i].ID)
			}
		}
		if v.TopMost || v.Input != "" {
			t.Errorf("step %d: a plain step asks nothing", step)
		}
	}
}

func TestOnChangeAndSeq(t *testing.T) {
	m := New()
	var n atomic.Int32
	m.OnChange(func() { n.Add(1) })
	if !m.Interactive() {
		t.Error("a machine with a window is interactive")
	}
	s0 := m.View().Seq
	m.Set(StepConnecting, "")
	m.Notice("  hello  ")
	m.SetCode("123456")
	if n.Load() != 3 || m.View().Seq != s0+3 || m.View().Notice != "hello" || m.View().Code != "123456" {
		t.Errorf("%d %+v", n.Load(), m.View())
	}
}

func TestSetBrandKeepsDefaultsForEmptyFields(t *testing.T) {
	m := New()
	logo := image.NewNRGBA(image.Rect(0, 0, 4, 4))
	m.SetBrand("", "", nil)
	if v := m.View(); v.Title != DefaultTitle || v.Message != DefaultMessage || v.Logo == nil {
		t.Fatalf("%+v", v)
	}
	m.SetBrand(" Acme IT ", "Help is here", logo)
	if v := m.View(); v.Title != "Acme IT" || v.Message != "Help is here" || v.Logo != image.Image(logo) {
		t.Fatalf("%+v", v)
	}
	m.SetBrand("", "", nil) // a later empty answer does not undo it
	if m.View().Title != "Acme IT" {
		t.Error("the brand was lost")
	}
}

var (
	yes = Button{ID: BtnAllow, Label: "Allow", Primary: true}
	no  = Button{ID: BtnDeny, Label: "Cancel"}
)

func ask(m *Machine, ctx context.Context) <-chan bool {
	out := make(chan bool, 1)
	go func() { out <- m.Ask(ctx, StepConsent, "Allow?", "details", yes, no) }()
	return out
}

func TestAskAllowAndDeny(t *testing.T) {
	for id, want := range map[string]bool{BtnAllow: true, BtnDeny: false} {
		m := New()
		got := ask(m, context.Background())
		waitStep(t, m, StepConsent)
		if v := m.View(); !v.TopMost || len(v.Buttons) != 2 || v.Heading != "Allow?" {
			t.Fatalf("%+v", v)
		}
		m.Click(id, "")
		if r := <-got; r != want {
			t.Errorf("%s: %v", id, r)
		}
	}
}

func TestAskDeniedByCloseContextAndFinish(t *testing.T) {
	m := New()
	got := ask(m, context.Background())
	waitStep(t, m, StepConsent)
	m.CloseRequested()
	if <-got {
		t.Error("closing the window during consent allowed")
	}

	ctx, cancel := context.WithCancel(context.Background())
	m = New()
	got = ask(m, ctx)
	waitStep(t, m, StepConsent)
	cancel()
	if <-got {
		t.Error("a canceled context allowed")
	}

	m = New()
	got = ask(m, context.Background())
	waitStep(t, m, StepConsent)
	m.Close()
	if <-got {
		t.Error("a finished splash allowed")
	}
}

func TestPrompt(t *testing.T) {
	m := New()
	type r struct {
		s  string
		ok bool
	}
	out := make(chan r, 1)
	go func() {
		s, ok := m.Prompt(context.Background(), "Link code", "d", "Code")
		out <- r{s, ok}
	}()
	waitStep(t, m, StepPrompt)
	if v := m.View(); v.Input != "Code" || len(v.Buttons) != 2 {
		t.Fatalf("%+v", v)
	}
	m.Click(BtnOK, "7K4-MQ9-2XR")
	if got := <-out; got.s != "7K4-MQ9-2XR" || !got.ok {
		t.Errorf("%+v", got)
	}
	go func() {
		s, ok := m.Prompt(context.Background(), "Link code", "d", "Code")
		out <- r{s, ok}
	}()
	waitStep(t, m, StepPrompt)
	time.Sleep(20 * time.Millisecond)
	m.Click(BtnCancel, "typed")
	if got := <-out; got.ok || got.s != "" {
		t.Errorf("cancel: %+v", got)
	}
}

func TestEndFromEitherSide(t *testing.T) {
	// From the user: End session while active, and the window's close button
	// while waiting or active.
	for _, how := range []string{"button", "close"} {
		m := New()
		m.Set(StepActive, "")
		select {
		case <-m.EndRequested():
			t.Fatal("ended before the user asked")
		default:
		}
		if how == "button" {
			m.Click(BtnEnd, "")
		} else {
			m.CloseRequested()
		}
		select {
		case <-m.EndRequested():
		default:
			t.Errorf("%s did not end the session", how)
		}
		m.Click(BtnEnd, "") // twice is harmless
	}
	m := New()
	m.Set(StepWaiting, "")
	m.CloseRequested()
	select {
	case <-m.EndRequested():
	default:
		t.Error("closing while waiting did not end")
	}
	// From the server: the runner moves to ended and the window can close.
	m = New()
	m.Set(StepEnded, "")
	m.CloseRequested()
	select {
	case <-m.Closed():
	default:
		t.Error("closing a finished splash did not finish it")
	}
	// Closing the window while the session is only starting does nothing.
	m = New()
	m.CloseRequested()
	select {
	case <-m.Closed():
		t.Error("closed while starting")
	case <-m.EndRequested():
		t.Error("ended while starting")
	default:
	}
}

func TestLingerAndNilEnd(t *testing.T) {
	m := New()
	start := time.Now()
	m.Linger(time.Hour) // no window: at once
	if time.Since(start) > time.Second {
		t.Error("lingered without a window")
	}
	m.OnChange(func() {})
	m.Set(StepEnded, "")
	go func() {
		time.Sleep(20 * time.Millisecond)
		m.Click(BtnClose, "")
	}()
	m.Linger(time.Hour)
	select {
	case <-m.Closed():
	default:
		t.Error("Close did not end the linger")
	}
	m2 := New()
	m2.OnChange(func() {})
	m2.Linger(10 * time.Millisecond) // times out
	var nilM *Machine
	if nilM.EndRequested() != nil {
		t.Error("a nil machine never ends")
	}
}

func TestErrorViewKeepsTheMessage(t *testing.T) {
	m := New()
	m.Set(StepError, "the ticket has expired")
	if v := m.View(); v.Detail != "the ticket has expired" || v.Heading != "Something went wrong" {
		t.Errorf("%+v", v)
	}
}
