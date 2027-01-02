// Package splash is the Quick Assist runner's one window (ADR-0080): the
// branded splash that says what the program is doing, asks the user's consent
// and every other question, and holds the "End session" button. Nothing the
// runner says to its user needs a console.
//
// This file is the state machine and holds no window code: the Windows window
// (window_windows.go) draws a View and reports clicks, and tests drive the
// machine without any GUI.
package splash

import (
	"context"
	"image"
	"image/color"
	"image/draw"
	"strings"
	"sync"
	"time"
)

// Step is what the runner is doing, in the words the user sees.
type Step int

// The steps, in the order a session passes through them.
const (
	StepStarting Step = iota
	StepConnecting
	StepConsent
	StepPrompt
	StepWaiting
	StepActive
	StepOffer
	StepEnding
	StepEnded
	StepError
)

// Button ids the window reports.
const (
	BtnAllow   = "allow"
	BtnDeny    = "deny"
	BtnEnd     = "end"
	BtnClose   = "close"
	BtnInstall = "install"
	BtnNotNow  = "notnow"
	BtnOK      = "ok"
	BtnCancel  = "cancel"
)

// Button is one button of the window.
type Button struct {
	ID      string
	Label   string
	Primary bool
}

// Default texts, shown at once and kept when the server's branding cannot be
// fetched or is empty.
const (
	DefaultTitle   = "EasyRMM remote support"
	DefaultMessage = "A technician is about to help you with this computer."
)

// View is everything the window shows.
type View struct {
	Step    Step
	Heading string
	Detail  string
	Notice  string
	// Code is the session code the user reads to the technician.
	Code    string
	Title   string
	Message string
	Logo    image.Image
	Buttons []Button
	// Theme is the window's color scheme (ADR-0145): "dark" (the default) or
	// "light". Accent, when set, is a "#rrggbb" color that replaces the
	// built-in accent (the code, the primary button hint).
	Theme  string
	Accent string
	// Input, when not empty, is the label of a text box.
	Input string
	// TopMost asks the window to sit above others (questions only).
	TopMost bool
	// Seq grows with every change.
	Seq int
}

var headings = map[Step]string{
	StepStarting:   "Starting",
	StepConnecting: "Connecting to the support server",
	StepWaiting:    "Waiting for the technician",
	StepActive:     "Session active",
	StepEnding:     "Ending the session",
	StepEnded:      "Session ended",
	StepError:      "Something went wrong",
}

type answer struct {
	id   string
	text string
}

// Machine holds the splash's state and the user's answers. Its methods are
// safe to call from any goroutine.
type Machine struct {
	mu       sync.Mutex
	view     View
	onChange func()
	// asking is the question waiting for an answer; nil when none.
	asking    chan answer
	end       chan struct{}
	endOnce   sync.Once
	closed    chan struct{}
	closeOnce sync.Once
	attached  bool
}

// New is a machine showing the default splash.
func New() *Machine {
	m := &Machine{end: make(chan struct{}), closed: make(chan struct{})}
	m.view = View{Step: StepStarting, Heading: headings[StepStarting], Title: DefaultTitle, Message: DefaultMessage, Logo: DefaultLogo(), Theme: "dark"}
	return m
}

// OnChange sets the function called after every change (the window posts a
// message to itself). It must not block or call back into the machine.
func (m *Machine) OnChange(f func()) {
	m.mu.Lock()
	m.onChange = f
	m.attached = true
	m.mu.Unlock()
}

// Interactive says a window is showing the machine, so the user can read the
// last state before the program exits.
func (m *Machine) Interactive() bool {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.attached
}

// View is the current view.
func (m *Machine) View() View {
	m.mu.Lock()
	defer m.mu.Unlock()
	return m.view
}

func (m *Machine) change(f func(v *View)) {
	m.mu.Lock()
	f(&m.view)
	m.view.Seq++
	cb := m.onChange
	m.mu.Unlock()
	if cb != nil {
		cb()
	}
}

// Set moves to a step that asks nothing: the heading comes from the step, the
// detail says more. Active has the End session button; ended and error have
// Close.
func (m *Machine) Set(s Step, detail string) {
	m.change(func(v *View) {
		v.Step, v.Heading, v.Detail, v.Input, v.TopMost = s, headings[s], detail, "", false
		v.Buttons = nil
		switch s {
		case StepActive:
			v.Buttons = []Button{{ID: BtnEnd, Label: "End session", Primary: true}}
		case StepWaiting:
			v.Buttons = []Button{{ID: BtnEnd, Label: "Cancel"}}
		case StepEnded, StepError:
			v.Buttons = []Button{{ID: BtnClose, Label: "Close", Primary: true}}
		}
	})
}

// SetCode shows the session code.
func (m *Machine) SetCode(code string) { m.change(func(v *View) { v.Code = code }) }

// SetTheme sets the window's color scheme and accent (ADR-0145). An empty
// theme keeps the default (dark); an empty accent keeps the built-in one.
func (m *Machine) SetTheme(theme, accent string) {
	m.change(func(v *View) {
		if t := strings.TrimSpace(theme); t != "" {
			v.Theme = t
		}
		if a := strings.TrimSpace(accent); a != "" {
			v.Accent = a
		}
	})
}

// Notice shows one short line under the detail (a warning, a fallback, a
// failure that does not end the session). An empty notice clears it.
func (m *Machine) Notice(text string) {
	m.change(func(v *View) { v.Notice = strings.TrimSpace(text) })
}

// SetBrand swaps in the server's branding. An empty field keeps the default; a
// nil logo keeps the one shown.
func (m *Machine) SetBrand(title, message string, logo image.Image) {
	m.change(func(v *View) {
		if t := strings.TrimSpace(title); t != "" {
			v.Title = t
		}
		if t := strings.TrimSpace(message); t != "" {
			v.Message = t
		}
		if logo != nil {
			v.Logo = logo
		}
	})
}

// Ask shows a question with two buttons and waits for the answer: true for
// yes. It answers no when the user closes the window or ctx ends.
func (m *Machine) Ask(ctx context.Context, s Step, heading, detail string, yes, no Button) bool {
	a, ok := m.ask(ctx, s, heading, detail, "", []Button{yes, no})
	return ok && a.id == yes.ID
}

// Prompt shows a text box with a label and waits for the text; ok is false
// when the user cancels or closes the window.
func (m *Machine) Prompt(ctx context.Context, heading, detail, label string) (string, bool) {
	a, ok := m.ask(ctx, StepPrompt, heading, detail, label, []Button{{ID: BtnOK, Label: "Continue", Primary: true}, {ID: BtnCancel, Label: "Cancel"}})
	if !ok || a.id != BtnOK {
		return "", false
	}
	return a.text, true
}

func (m *Machine) ask(ctx context.Context, s Step, heading, detail, input string, buttons []Button) (answer, bool) {
	ch := make(chan answer, 1)
	m.mu.Lock()
	m.asking = ch
	m.mu.Unlock()
	m.change(func(v *View) {
		v.Step, v.Heading, v.Detail, v.Input, v.Buttons, v.TopMost = s, heading, detail, input, buttons, true
	})
	defer func() {
		m.mu.Lock()
		m.asking = nil
		m.mu.Unlock()
	}()
	select {
	case a := <-ch:
		return a, true
	case <-m.closed:
		return answer{}, false
	case <-ctx.Done():
		return answer{}, false
	}
}

// Click is a button the window reports, with the text box's content.
func (m *Machine) Click(id, text string) {
	m.mu.Lock()
	ch := m.asking
	m.mu.Unlock()
	switch {
	case ch != nil:
		select {
		case ch <- answer{id, text}:
		default:
		}
	case id == BtnEnd:
		m.endOnce.Do(func() { close(m.end) })
	case id == BtnClose:
		m.Close()
	}
}

// CloseRequested is the user closing the window: a question is answered no,
// a running or waiting session is ended, and a finished one is closed.
func (m *Machine) CloseRequested() {
	m.mu.Lock()
	ch, step := m.asking, m.view.Step
	m.mu.Unlock()
	switch {
	case ch != nil:
		select {
		case ch <- answer{id: BtnDeny}:
		default:
		}
	case step == StepEnded || step == StepError:
		m.Close()
	case step == StepWaiting || step == StepActive:
		m.endOnce.Do(func() { close(m.end) })
	}
}

// EndRequested is closed when the user ends the session from the window.
func (m *Machine) EndRequested() <-chan struct{} {
	if m == nil {
		return nil
	}
	return m.end
}

// Closed is closed when the splash is finished and the window can go.
func (m *Machine) Closed() <-chan struct{} { return m.closed }

// Close finishes the splash.
func (m *Machine) Close() { m.closeOnce.Do(func() { close(m.closed) }) }

// Linger keeps the last state on screen for up to d, until the user clicks
// Close. Without a window it returns at once.
func (m *Machine) Linger(d time.Duration) {
	if !m.Interactive() {
		return
	}
	select {
	case <-m.closed:
	case <-time.After(d):
	}
}

// Palette is the window's colors for a theme (ADR-0145). It is computed here,
// without any window code, so it can be tested on any platform.
type Palette struct {
	Bg      color.NRGBA // the window background
	Surface color.NRGBA // the logo tile behind a transparent logo
	Text    color.NRGBA // the title and headings
	Subtext color.NRGBA // the message and secondary text
	Divider color.NRGBA // the rule under the header
	Accent  color.NRGBA // the session code and primary emphasis
	Notice  color.NRGBA // the warning line
}

// PaletteFor returns the colors for a theme ("light" or, by default, "dark").
// A non-empty accent that parses as #rgb or #rrggbb replaces the accent.
func PaletteFor(theme, accent string) Palette {
	p := Palette{ // dark (the default): the EasyRMM console's dark surfaces
		Bg:      color.NRGBA{0x0b, 0x0f, 0x17, 0xff},
		Surface: color.NRGBA{0x12, 0x18, 0x24, 0xff},
		Text:    color.NRGBA{0xe6, 0xeb, 0xf2, 0xff},
		Subtext: color.NRGBA{0x9a, 0xa6, 0xb8, 0xff},
		Divider: color.NRGBA{0x24, 0x30, 0x44, 0xff},
		Accent:  color.NRGBA{0x4f, 0x8c, 0xff, 0xff},
		Notice:  color.NRGBA{0xfb, 0xbf, 0x24, 0xff},
	}
	if strings.EqualFold(strings.TrimSpace(theme), "light") {
		p = Palette{
			Bg:      color.NRGBA{0xff, 0xff, 0xff, 0xff},
			Surface: color.NRGBA{0xff, 0xff, 0xff, 0xff},
			Text:    color.NRGBA{0x11, 0x18, 0x27, 0xff},
			Subtext: color.NRGBA{0x4b, 0x55, 0x63, 0xff},
			Divider: color.NRGBA{0xe5, 0xe7, 0xeb, 0xff},
			Accent:  color.NRGBA{0x25, 0x63, 0xeb, 0xff},
			Notice:  color.NRGBA{0xb4, 0x53, 0x09, 0xff},
		}
	}
	if c, ok := parseHexColor(accent); ok {
		p.Accent = c
	}
	return p
}

// parseHexColor reads #rgb or #rrggbb; ok is false for anything else.
func parseHexColor(s string) (color.NRGBA, bool) {
	s = strings.TrimSpace(s)
	if len(s) == 0 || s[0] != '#' {
		return color.NRGBA{}, false
	}
	h := s[1:]
	hex := func(b byte) (byte, bool) {
		switch {
		case b >= '0' && b <= '9':
			return b - '0', true
		case b >= 'a' && b <= 'f':
			return b - 'a' + 10, true
		case b >= 'A' && b <= 'F':
			return b - 'A' + 10, true
		}
		return 0, false
	}
	switch len(h) {
	case 3:
		r, rok := hex(h[0])
		g, gok := hex(h[1])
		b, bok := hex(h[2])
		if rok && gok && bok {
			return color.NRGBA{r * 17, g * 17, b * 17, 0xff}, true
		}
	case 6:
		var v [3]byte
		for i := range 3 {
			hi, hok := hex(h[i*2])
			lo, lok := hex(h[i*2+1])
			if !hok || !lok {
				return color.NRGBA{}, false
			}
			v[i] = hi<<4 | lo
		}
		return color.NRGBA{v[0], v[1], v[2], 0xff}, true
	}
	return color.NRGBA{}, false
}

// DefaultLogo is the EasyRMM mark: a rounded blue square with a white E,
// drawn here so no file is shipped or fetched.
func DefaultLogo() image.Image {
	const n = 128
	img := image.NewNRGBA(image.Rect(0, 0, n, n))
	blue := color.NRGBA{R: 0x25, G: 0x63, B: 0xeb, A: 0xff}
	const r = 24
	for y := range n {
		for x := range n {
			dx, dy := 0, 0
			if x < r {
				dx = r - x
			} else if x >= n-r {
				dx = x - (n - r - 1)
			}
			if y < r {
				dy = r - y
			} else if y >= n-r {
				dy = y - (n - r - 1)
			}
			if dx*dx+dy*dy <= r*r {
				img.SetNRGBA(x, y, blue)
			}
		}
	}
	white := image.NewUniform(color.White)
	for _, b := range []image.Rectangle{
		image.Rect(40, 32, 52, 96), image.Rect(40, 32, 90, 44), image.Rect(40, 56, 82, 68), image.Rect(40, 84, 90, 96),
	} {
		draw.Draw(img, b, white, image.Point{}, draw.Src)
	}
	return img
}
