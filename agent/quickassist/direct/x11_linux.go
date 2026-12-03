//go:build linux

package direct

import (
	"errors"
	"fmt"
	"math"
	"os"
	"strings"
	"sync"

	"github.com/jezek/xgb"
	"github.com/jezek/xgb/randr"
	"github.com/jezek/xgb/xfixes"
	"github.com/jezek/xgb/xproto"
	"github.com/jezek/xgb/xtest"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// The Direct engine on Linux works on X11: the screen is read with GetImage,
// input is injected with XTest, and the pointer's shape comes from XFixes.
// Wayland is not supported: a Wayland session lets a program see the screen
// and send input only through a permission portal that asks the user, and
// that route is not built. The session then uses MeshAgent, and says why.

// ErrWayland is the answer on a Wayland desktop.
var ErrWayland = errors.New("this desktop uses Wayland, which does not let a program see the screen or send input without its own permission portal; the Direct engine supports X11 only")

func i16(v int) int16  { return int16(max(math.MinInt16, min(v, math.MaxInt16))) } //nolint:gosec // clamped
func u16(v int) uint16 { return uint16(max(0, min(v, math.MaxUint16))) }           //nolint:gosec // clamped

// openX11 connects to the user's display.
func openX11() (*xgb.Conn, *xproto.ScreenInfo, error) {
	if strings.EqualFold(os.Getenv("XDG_SESSION_TYPE"), "wayland") {
		return nil, nil, ErrWayland
	}
	if os.Getenv("DISPLAY") == "" {
		return nil, nil, errors.New("there is no X11 display to share (DISPLAY is not set)")
	}
	c, err := dialX11()
	if err != nil {
		return nil, nil, fmt.Errorf("connecting to the X11 display: %w", err)
	}
	return c, xproto.Setup(c).DefaultScreen(c), nil
}

// dialX11 connects with the xgb library, which panics on a DISPLAY it cannot
// parse: that is an error here.
func dialX11() (c *xgb.Conn, err error) {
	defer func() {
		if r := recover(); r != nil {
			c, err = nil, fmt.Errorf("the DISPLAY %q cannot be used", os.Getenv("DISPLAY"))
		}
	}()
	return xgb.NewConn()
}

type x11Capturer struct {
	c    *xgb.Conn
	root xproto.Window
	mons []qadirect.Monitor
	mu   sync.Mutex
}

// NewCapturer is the X11 screen.
func NewCapturer() (Capturer, error) {
	c, scr, err := openX11()
	if err != nil {
		return nil, err
	}
	d := &x11Capturer{c: c, root: scr.Root}
	for _, f := range xproto.Setup(c).PixmapFormats {
		if f.Depth == scr.RootDepth && f.BitsPerPixel != 32 {
			c.Close()
			return nil, fmt.Errorf("the screen uses %d bits a pixel; the Direct engine needs 32", f.BitsPerPixel)
		}
	}
	d.mons = d.listMonitors(scr)
	return d, nil
}

// listMonitors uses RandR where the server has it, else the one big screen.
func (d *x11Capturer) listMonitors(scr *xproto.ScreenInfo) []qadirect.Monitor {
	var out []qadirect.Monitor
	if randr.Init(d.c) == nil {
		if r, err := randr.GetMonitors(d.c, d.root, true).Reply(); err == nil {
			for _, m := range r.Monitors {
				if m.Width > 0 && m.Height > 0 {
					out = append(out, qadirect.Monitor{X: int(m.X), Y: int(m.Y), W: int(m.Width), H: int(m.Height), Primary: m.Primary, Scale: 100})
				}
			}
		}
	}
	if len(out) == 0 {
		out = []qadirect.Monitor{{W: int(scr.WidthInPixels), H: int(scr.HeightInPixels), Primary: true, Scale: 100}}
	}
	for i := range out {
		if out[i].Primary {
			out[0], out[i] = out[i], out[0]
			break
		}
	}
	out[0].Primary = true
	for i := range out {
		out[i].ID = i
	}
	return out
}

func (d *x11Capturer) Monitors() ([]qadirect.Monitor, error) { return d.mons, nil }

// Secure: an X11 session has no secure desktop a program cannot reach.
func (d *x11Capturer) Secure() bool { return false }

func (d *x11Capturer) Grab(i int, img *Image) (bool, error) {
	if i < 0 || i >= len(d.mons) {
		return false, errors.New("no such screen")
	}
	m := d.mons[i]
	d.mu.Lock()
	defer d.mu.Unlock()
	r, err := xproto.GetImage(d.c, xproto.ImageFormatZPixmap, xproto.Drawable(d.root), i16(m.X), i16(m.Y), u16(m.W), u16(m.H), 0xffffffff).Reply()
	if err != nil {
		return false, fmt.Errorf("reading the screen: %w", err)
	}
	if len(r.Data) < m.W*m.H*4 {
		return false, errors.New("the screen gave a short picture")
	}
	copy(img.Pix, r.Data[:m.W*m.H*4])
	return true, nil
}

func (d *x11Capturer) Close() error {
	d.c.Close()
	return nil
}

// x11Injector sends input with the XTest extension.
type x11Injector struct {
	c    *xgb.Conn
	root xproto.Window
	mu   sync.Mutex
	// keysyms maps a typed character to a key code, from the keyboard layout.
	keymap map[rune]byte
}

// NewInjector is XTest input; nil when the display has no XTest.
func NewInjector() Injector {
	c, scr, err := openX11()
	if err != nil {
		return nil
	}
	if xtest.Init(c) != nil {
		c.Close()
		return nil
	}
	inj := &x11Injector{c: c, root: scr.Root, keymap: map[rune]byte{}}
	inj.loadKeymap()
	return inj
}

// loadKeymap reads which key types which character, so a character the
// viewer sent without a key can still be typed when the layout has it.
func (x *x11Injector) loadKeymap() {
	setup := xproto.Setup(x.c)
	first, last := setup.MinKeycode, setup.MaxKeycode
	r, err := xproto.GetKeyboardMapping(x.c, first, byte(last-first+1)).Reply()
	if err != nil || r.KeysymsPerKeycode == 0 {
		return
	}
	per := int(r.KeysymsPerKeycode)
	for k := range int(last-first) + 1 {
		for j := range min(per, 2) { // the plain and the shifted symbol
			sym := r.Keysyms[k*per+j]
			var ch rune
			switch {
			case sym >= 0x20 && sym <= 0x7e, sym >= 0xa0 && sym <= 0xff:
				ch = rune(sym) //nolint:gosec // a Latin-1 keysym is its character
			case sym >= 0x1000000 && sym <= 0x110ffff:
				ch = rune(sym - 0x1000000) //nolint:gosec // a Unicode keysym
			}
			if ch != 0 && j == 0 {
				if _, ok := x.keymap[ch]; !ok {
					x.keymap[ch] = byte(int(first) + k) //nolint:gosec // within MinKeycode..MaxKeycode
				}
			}
		}
	}
}

// evdev gives the Linux key code (the scan code set 1 number for plain keys),
// and the extended keys' own; X's key code is that plus 8.
var evdevExtended = map[uint16]byte{
	0x1c: 96, 0x1d: 97, 0x35: 98, 0x37: 99, 0x38: 100, 0x47: 102, 0x48: 103, 0x49: 104, 0x4b: 105, 0x4d: 106,
	0x4f: 107, 0x50: 108, 0x51: 109, 0x52: 110, 0x53: 111, 0x5b: 125, 0x5c: 126, 0x5d: 127,
}

func x11KeyCode(k Key) (byte, bool) {
	if k.Extended {
		e, ok := evdevExtended[k.Scan]
		return e + 8, ok
	}
	if k.Scan == 0 || k.Scan > 0x58 {
		return 0, false
	}
	return byte(k.Scan) + 8, true //nolint:gosec // at most 0x58
}

const (
	xKeyPress, xKeyRelease, xButtonPress, xButtonRelease, xMotion = 2, 3, 4, 5, 6
)

func (x *x11Injector) Inject(in qadirect.Input, m qadirect.Monitor) error {
	x.mu.Lock()
	defer x.mu.Unlock()
	fake := func(typ, detail byte, px, py int) error {
		return xtest.FakeInputChecked(x.c, typ, detail, 0, x.root, i16(px), i16(py), 0).Check()
	}
	switch in.Type {
	case qadirect.InputMove, qadirect.InputDown, qadirect.InputUp:
		px, py := m.X+clamp(in.X, 0, m.W-1), m.Y+clamp(in.Y, 0, m.H-1)
		if in.Type != qadirect.InputMove && insideProtected(px, py) {
			return errors.New("the user's own controls are not for the technician")
		}
		if err := fake(xMotion, 0, px, py); err != nil {
			return err
		}
		btn := byte(1)
		switch in.Button {
		case ButtonMiddle:
			btn = 2
		case ButtonRight:
			btn = 3
		}
		switch in.Type {
		case qadirect.InputDown:
			return fake(xButtonPress, btn, 0, 0)
		case qadirect.InputUp:
			return fake(xButtonRelease, btn, 0, 0)
		}
		return nil
	case qadirect.InputWheel:
		click := func(b byte) error {
			if err := fake(xButtonPress, b, 0, 0); err != nil {
				return err
			}
			return fake(xButtonRelease, b, 0, 0)
		}
		var err error
		if in.DY != 0 {
			b := byte(4) // up
			if in.DY > 0 {
				b = 5
			}
			err = click(b)
		}
		if in.DX != 0 && err == nil {
			b := byte(6) // left
			if in.DX > 0 {
				b = 7
			}
			err = click(b)
		}
		return err
	case qadirect.InputKeyDown, qadirect.InputKeyUp:
		typ := byte(xKeyPress)
		if in.Type == qadirect.InputKeyUp {
			typ = xKeyRelease
		}
		if k, ok := KeyFor(in.Code); ok {
			if code, ok := x11KeyCode(k); ok {
				return fake(typ, code, 0, 0)
			}
		}
		if r, ok := Printable(in.Char); ok {
			if code, ok := x.keymap[r]; ok {
				return fake(typ, code, 0, 0)
			}
		}
		return errors.New("a key the engine does not know")
	}
	return errors.New("an event the engine does not know")
}

func clamp(v, lo, hi int) int { return max(lo, min(v, hi)) }

// x11Cursor reads the pointer's name from XFixes.
type x11Cursor struct {
	c  *xgb.Conn
	mu sync.Mutex
}

// NewCursorSource is the X11 pointer's shape; nil without XFixes.
func NewCursorSource() CursorSource {
	c, _, err := openX11()
	if err != nil {
		return nil
	}
	if xfixes.Init(c) != nil {
		c.Close()
		return nil
	}
	if _, err := xfixes.QueryVersion(c, 4, 0).Reply(); err != nil {
		c.Close()
		return nil
	}
	return &x11Cursor{c: c}
}

var cursorNames = map[string]string{
	"left_ptr": "default", "default": "default", "arrow": "default", "top_left_arrow": "default",
	"xterm": "text", "text": "text", "ibeam": "text",
	"hand1": "pointer", "hand2": "pointer", "pointer": "pointer", "pointing_hand": "pointer",
	"watch": "wait", "wait": "wait", "left_ptr_watch": "progress", "progress": "progress",
	"crosshair": "crosshair", "cross": "crosshair", "tcross": "crosshair",
	"fleur": "move", "move": "move", "size_all": "move",
	"crossed_circle": "not-allowed", "not-allowed": "not-allowed", "forbidden": "not-allowed", "x_cursor": "not-allowed",
	"question_arrow": "help", "help": "help", "whats_this": "help",
	"sb_v_double_arrow": "ns-resize", "ns-resize": "ns-resize", "row-resize": "ns-resize", "top_side": "ns-resize", "bottom_side": "ns-resize", "size_ver": "ns-resize",
	"sb_h_double_arrow": "ew-resize", "ew-resize": "ew-resize", "col-resize": "ew-resize", "left_side": "ew-resize", "right_side": "ew-resize", "size_hor": "ew-resize",
	"top_left_corner": "nwse-resize", "bottom_right_corner": "nwse-resize", "nwse-resize": "nwse-resize", "size_fdiag": "nwse-resize",
	"top_right_corner": "nesw-resize", "bottom_left_corner": "nesw-resize", "nesw-resize": "nesw-resize", "size_bdiag": "nesw-resize",
}

func (x *x11Cursor) Shape() string {
	x.mu.Lock()
	defer x.mu.Unlock()
	r, err := xfixes.GetCursorImageAndName(x.c).Reply()
	if err != nil {
		return "default"
	}
	if s, ok := cursorNames[strings.ToLower(r.Name)]; ok {
		return s
	}
	return "default"
}

// Platform says what this system provides besides capture and input.
func Platform() Extras {
	return Extras{Overlay: NewOverlay(), Cursor: NewCursorSource(), Clip: NewClipboard(), Files: FolderSink{Dir: DefaultFolder()}}
}

// Close ends the connection.
func (x *x11Injector) Close() error { x.c.Close(); return nil }

// Close ends the connection.
func (x *x11Cursor) Close() error { x.c.Close(); return nil }
