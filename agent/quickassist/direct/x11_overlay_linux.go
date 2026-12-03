//go:build linux

package direct

import (
	"fmt"
	"strings"
	"sync"
	"time"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/shape"
	"github.com/jezek/xgb/xproto"
)

// The "being controlled" border and bar on X11 (ADR-0095): four red bars round
// every screen and a bar at the top of the main screen with who is
// controlling and the user's switches (pause, clipboard, files). Ctrl+Alt+P
// pauses and resumes. The windows ignore the window manager, so they stay on
// top, and the injector drops the technician's clicks on the bar.

const (
	x11Red     = 0xC81E1E
	x11Dark    = 0x961414
	x11Amber   = 0x966400
	x11Light   = 0xF5F5F5
	x11White   = 0xFFFFFF
	x11Ink     = 0x1E1E1E
	x11KeyP    = 25 + 8 // evdev KEY_P, plus 8
	x11Ctrl    = 0x4
	x11Alt     = 0x8 // Mod1
	x11Lock    = 0x2
	x11NumLock = 0x10 // Mod2
	x11Thick   = 4
	x11BarW    = 760
	x11BarH    = 40
)

type x11Overlay struct {
	mu    sync.Mutex
	state *x11Showing
}

// NewOverlay is the border and bar of this display.
func NewOverlay() Overlay { return &x11Overlay{} }

type x11Showing struct {
	c        *xgb.Conn
	root     xproto.Window
	ctl      *Controls
	who      string
	bar      xproto.Window
	gc       xproto.Gcontext
	frames   []xproto.Window
	buttons  [3][4]int // x, y, w, h in the bar's pixels
	hotkeyOK bool
	hasFont  bool
	done     chan struct{}
	stop     chan struct{}
}

func (o *x11Overlay) Show(who string, c *Controls) error {
	o.mu.Lock()
	defer o.mu.Unlock()
	if o.state != nil {
		return nil
	}
	conn, scr, err := openX11()
	if err != nil {
		return err
	}
	s := &x11Showing{c: conn, root: scr.Root, ctl: c, who: who, done: make(chan struct{}), stop: make(chan struct{})}
	if err := s.build(scr); err != nil {
		s.teardown()
		return err
	}
	go s.loop()
	go s.keepOnTop()
	o.state = s
	return nil
}

func (o *x11Overlay) Hide() {
	o.mu.Lock()
	s := o.state
	o.state = nil
	o.mu.Unlock()
	if s == nil {
		return
	}
	close(s.stop)
	s.teardown()
	<-s.done
}

func (s *x11Showing) window(scr *xproto.ScreenInfo, x, y, w, h int, pixel uint32, events uint32) (xproto.Window, error) {
	id, err := xproto.NewWindowId(s.c)
	if err != nil {
		return 0, err
	}
	err = xproto.CreateWindowChecked(s.c, scr.RootDepth, id, scr.Root, i16(x), i16(y), u16(w), u16(h), 0, xproto.WindowClassInputOutput, scr.RootVisual,
		xproto.CwBackPixel|xproto.CwOverrideRedirect|xproto.CwEventMask, []uint32{pixel, 1, events}).Check()
	return id, err
}

func (s *x11Showing) build(scr *xproto.ScreenInfo) error {
	cap := &x11Capturer{c: s.c, root: s.root}
	mons := cap.listMonitors(scr)
	_ = shape.Init(s.c)
	for _, m := range mons {
		for _, r := range [][4]int{{m.X, m.Y, m.W, x11Thick}, {m.X, m.Y + m.H - x11Thick, m.W, x11Thick}, {m.X, m.Y, x11Thick, m.H}, {m.X + m.W - x11Thick, m.Y, x11Thick, m.H}} {
			w, err := s.window(scr, r[0], r[1], r[2], r[3], x11Red, 0)
			if err != nil {
				return fmt.Errorf("making the border: %w", err)
			}
			s.frames = append(s.frames, w)
			// The border lets clicks through: its input region is empty.
			_ = shape.RectanglesChecked(s.c, shape.SoSet, shape.SkInput, 0, w, 0, 0, nil).Check()
			_ = xproto.MapWindowChecked(s.c, w).Check()
		}
	}
	main := mons[0]
	bx, by := main.X+(main.W-x11BarW)/2, main.Y+x11Thick
	bar, err := s.window(scr, bx, by, x11BarW, x11BarH, x11Dark, xproto.EventMaskExposure|xproto.EventMaskButtonPress)
	if err != nil {
		return fmt.Errorf("making the bar: %w", err)
	}
	s.bar = bar
	x := 310
	for i, w := range []int{170, 130, 110} {
		s.buttons[i] = [4]int{x, 6, w, x11BarH - 12}
		x += w + 6
	}
	gc, err := xproto.NewGcontextId(s.c)
	if err != nil {
		return err
	}
	s.gc = gc
	vals := []uint32{x11White, x11Dark}
	mask := uint32(xproto.GcForeground | xproto.GcBackground)
	for _, name := range []string{"9x15", "fixed", "6x13", "7x13"} {
		f, ferr := xproto.NewFontId(s.c)
		if ferr != nil {
			break
		}
		if xproto.OpenFontChecked(s.c, f, uint16(len(name)), name).Check() == nil { //nolint:gosec // a short literal
			vals, mask, s.hasFont = append(vals, uint32(f)), mask|xproto.GcFont, true
			break
		}
	}
	if err := xproto.CreateGCChecked(s.c, gc, xproto.Drawable(bar), mask, vals).Check(); err != nil {
		return err
	}
	// Ctrl+Alt+P, with and without Caps Lock and Num Lock.
	s.hotkeyOK = true
	for _, extra := range []uint16{0, x11Lock, x11NumLock, x11Lock | x11NumLock} {
		if xproto.GrabKeyChecked(s.c, false, s.root, x11Ctrl|x11Alt|extra, x11KeyP, xproto.GrabModeAsync, xproto.GrabModeAsync).Check() != nil {
			s.hotkeyOK = false
		}
	}
	protected.Store(&screenRect{bx, by, bx + x11BarW, by + x11BarH})
	if err := xproto.MapWindowChecked(s.c, bar).Check(); err != nil {
		return err
	}
	s.paint()
	return nil
}

// keepOnTop raises the windows now and then, since nothing else stacks them.
func (s *x11Showing) keepOnTop() {
	t := time.NewTicker(time.Second)
	defer t.Stop()
	for {
		select {
		case <-s.stop:
			return
		case <-t.C:
			for _, w := range append(append([]xproto.Window{}, s.frames...), s.bar) {
				xproto.ConfigureWindow(s.c, w, xproto.ConfigWindowStackMode, []uint32{xproto.StackModeAbove})
			}
		}
	}
}

func (s *x11Showing) loop() {
	defer close(s.done)
	for {
		ev, err := s.c.WaitForEvent()
		if ev == nil && err == nil {
			return // the connection closed
		}
		switch e := ev.(type) {
		case xproto.ExposeEvent:
			if e.Window == s.bar && e.Count == 0 {
				s.paint()
			}
		case xproto.ButtonPressEvent:
			if e.Event == s.bar {
				s.click(int(e.EventX), int(e.EventY))
			}
		case xproto.KeyPressEvent:
			if e.Detail == x11KeyP {
				s.ctl.SetPaused(!s.ctl.Paused())
				s.paint()
			}
		}
	}
}

func (s *x11Showing) click(x, y int) {
	for i, b := range s.buttons {
		if x < b[0] || x >= b[0]+b[2] || y < b[1] || y >= b[1]+b[3] {
			continue
		}
		switch i {
		case 0:
			s.ctl.SetPaused(!s.ctl.Paused())
		case 1:
			s.ctl.SetClipboard(!s.ctl.ClipboardOn())
		case 2:
			s.ctl.SetFiles(!s.ctl.FilesOn())
		}
		s.paint()
		return
	}
}

func (s *x11Showing) fg(c uint32) {
	xproto.ChangeGC(s.c, s.gc, xproto.GcForeground, []uint32{c})
}

func (s *x11Showing) paint() {
	paused := s.ctl.Paused()
	bg := uint32(x11Dark)
	msg := s.who + " is controlling this computer"
	if paused {
		bg, msg = x11Amber, "Paused. Nothing is shared."
	}
	xproto.ChangeGC(s.c, s.gc, xproto.GcForeground|xproto.GcBackground, []uint32{x11White, bg})
	xproto.ChangeWindowAttributes(s.c, s.bar, xproto.CwBackPixel, []uint32{bg})
	xproto.ClearArea(s.c, false, s.bar, 0, 0, 0, 0)
	text := func(t string, x, y int) {
		if !s.hasFont {
			return
		}
		t = strings.Map(func(r rune) rune {
			if r < 0x20 || r > 0x7e {
				return '?'
			}
			return r
		}, t)
		if len(t) > 255 {
			t = t[:255]
		}
		xproto.ImageText8(s.c, byte(len(t)), xproto.Drawable(s.bar), s.gc, i16(x), i16(y), t) //nolint:gosec // at most 255
	}
	text(msg, 10, 26)
	labels := [3]string{"Pause (Ctrl+Alt+P)", "Clipboard: " + onOff(s.ctl.ClipboardOn()), "Files: " + onOff(s.ctl.FilesOn())}
	if !s.hotkeyOK {
		labels[0] = "Pause"
	}
	if paused {
		labels[0] = "Resume"
		if s.hotkeyOK {
			labels[0] = "Resume (Ctrl+Alt+P)"
		}
	}
	for i, b := range s.buttons {
		s.fg(x11Light)
		xproto.PolyFillRectangle(s.c, xproto.Drawable(s.bar), s.gc, []xproto.Rectangle{{X: i16(b[0]), Y: i16(b[1]), Width: u16(b[2]), Height: u16(b[3])}})
		xproto.ChangeGC(s.c, s.gc, xproto.GcForeground|xproto.GcBackground, []uint32{x11Ink, x11Light})
		text(labels[i], b[0]+8, b[1]+b[3]/2+5)
		xproto.ChangeGC(s.c, s.gc, xproto.GcForeground|xproto.GcBackground, []uint32{x11White, bg})
	}
}

func onOff(v bool) string {
	if v {
		return "on"
	}
	return "off"
}

func (s *x11Showing) teardown() {
	protected.Store(nil)
	if s.hotkeyOK {
		for _, extra := range []uint16{0, x11Lock, x11NumLock, x11Lock | x11NumLock} {
			xproto.UngrabKey(s.c, x11KeyP, s.root, x11Ctrl|x11Alt|extra)
		}
	}
	for _, w := range s.frames {
		xproto.DestroyWindow(s.c, w)
	}
	if s.bar != 0 {
		xproto.DestroyWindow(s.c, s.bar)
	}
	// Close the connection: the requests above are sent first, and the event
	// loop ends when the connection does.
	_, _ = xproto.GetInputFocus(s.c).Reply()
	s.c.Close()
}
