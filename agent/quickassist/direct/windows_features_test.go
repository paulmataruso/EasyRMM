//go:build windows

package direct

import (
	"math"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

func TestCheckedConversions(t *testing.T) {
	if u32(-5) != 0 || u32(7) != 7 || u32(1<<40) != math.MaxUint32 {
		t.Error("u32")
	}
	if i32(-1<<40) != math.MinInt32 || i32(1<<40) != math.MaxInt32 || i32(-3) != -3 {
		t.Error("i32")
	}
	// A register has the 32 bits of the result; the upper half is not part of it.
	if lowWord32(0xFFFFFFFF00000005) != 5 {
		t.Error("lowWord32")
	}
	if signed32(0xFFFFFFFF) != -1 || signed32(0x7FFFFFFF) != math.MaxInt32 || signed32(0x80000000) != math.MinInt32 || signed32(12) != 12 {
		t.Error("signed32")
	}
	if wheelData(-120) != 0xFFFFFF88 || wheelData(120) != 120 || wheelData(0) != 0 {
		t.Errorf("wheelData: %#x %#x", wheelData(-120), wheelData(120))
	}
	if u, ok := utf16Unit('é'); !ok || u != 'é' {
		t.Error("utf16Unit")
	}
	if _, ok := utf16Unit('😀'); ok {
		t.Error("a character outside the first plane fitted one UTF-16 unit")
	}
	if _, ok := utf16Unit(-1); ok {
		t.Error("utf16Unit of a negative")
	}
	if failed(0) || !failed(0x80004005) || failed(0x7FFFFFFF) {
		t.Error("failed")
	}
}

func TestMonitorsSayTheirScaling(t *testing.T) {
	m, err := monitors()
	if err != nil {
		t.Skipf("no screen in this session: %v", err)
	}
	for _, x := range m {
		if x.Scale < 100 || x.Scale > 500 {
			t.Errorf("screen %d has scaling %d%%", x.ID, x.Scale)
		}
	}
}

func TestCursorShapeIsOneTheRelayCarries(t *testing.T) {
	c := NewCursorSource()
	if s := c.Shape(); !qadirect.CursorShapes[s] {
		t.Fatalf("%q", s)
	}
	for _, s := range standardCursors {
		if !qadirect.CursorShapes[s.shape] {
			t.Errorf("%q is not a shape the relay carries", s.shape)
		}
	}
}

// In a session with a desktop, the clipboard takes text and gives it back, with
// the line ends the technician's side uses.
func TestClipboardRoundTrip(t *testing.T) {
	c := NewClipboard()
	if err := c.SetText("héllo\nwörld 日本"); err != nil {
		t.Skipf("no clipboard in this session: %v", err)
	}
	got, err := c.Text()
	if err != nil || got != "héllo\nwörld 日本" {
		t.Fatalf("%q %v", got, err)
	}
	if err := c.SetText("a\x00b"); err == nil {
		t.Error("a NUL in the text was taken")
	}
	if got, _ := c.Text(); got != "héllo\nwörld 日本" {
		t.Errorf("a refused text changed the clipboard: %q", got)
	}
}

// In a session with a desktop, the border and bar show, the bar is protected
// from the technician's clicks, and everything goes away on Hide.
func TestOverlayShowsAndHides(t *testing.T) {
	ov, ctl := NewOverlay(), NewControls()
	if err := ov.Show("Acme IT support", ctl); err != nil {
		t.Skipf("no desktop to draw on: %v", err)
	}
	r := protected.Load()
	if r == nil || r.right-r.left < 800 {
		t.Fatalf("%+v", r)
	}
	if !insideProtected(r.left+5, r.top+5) || insideProtected(r.left-1, r.top+5) {
		t.Error("the protected rectangle is wrong")
	}
	m, _ := monitors()
	inj := newInjector()
	click := qadirect.Input{Type: qadirect.InputDown, X: r.left + 5 - m[0].X, Y: r.top + 5 - m[0].Y}
	if err := inj.Inject(click, m[0]); err == nil {
		t.Error("the technician clicked the user's bar")
	}
	// The user's own click on the pause button, as the window procedure takes it.
	s := ov.(*winOverlay).state
	b := s.buttons[0]
	s.click(b.left+3, b.top+3)
	if !ctl.Paused() {
		t.Error("the pause button did nothing")
	}
	s.click(s.buttons[1].left+3, s.buttons[1].top+3)
	s.click(s.buttons[2].left+3, s.buttons[2].top+3)
	if ctl.ClipboardOn() || ctl.FilesOn() {
		t.Error("the switches did not turn off")
	}
	time.Sleep(100 * time.Millisecond)
	ov.Hide()
	ov.Hide() // twice is harmless
	if protected.Load() != nil {
		t.Error("the bar is still protected")
	}
	if err := ov.Show("again", ctl); err != nil {
		t.Fatal(err)
	}
	ov.Hide()
}

// The COM calls pass addresses of local variables as numbers; those variables
// must not sit on a goroutine stack that grows (and moves) while the call is
// made. Fresh goroutines have small stacks that grow at once, which is when a
// mistake shows: the call writes where the variable no longer is, and the
// session crashes. Many openings and grabs in fresh goroutines must all work.
func TestDXGIWorksInFreshGoroutines(t *testing.T) {
	if d, err := newDXGI(); err != nil {
		t.Skipf("desktop duplication is not available here (GDI is used): %v", err)
	} else {
		_ = d.Close()
	}
	// One at a time: the system allows only a few duplications of a screen at once.
	for range 40 {
		errs := make(chan error, 1)
		go func() {
			d, err := newDXGI()
			if err != nil {
				errs <- err
				return
			}
			defer func() { _ = d.Close() }()
			m, _ := d.Monitors()
			img := NewImage(m[0].W, m[0].H)
			for range 5 {
				if _, err := d.Grab(0, img); err != nil {
					errs <- err
					return
				}
			}
			errs <- nil
		}()
		if err := <-errs; err != nil {
			t.Fatal(err)
		}
	}
}
