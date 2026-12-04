//go:build linux

package direct

import (
	"testing"

	"github.com/jezek/xgb/randr"
	"github.com/jezek/xgb/xproto"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// Two screens side by side (RandR monitors on one virtual display): each is
// listed with its own place, the picture of the second is its own half of the
// desktop, and a click on it lands on the second half.
func TestX11SeveralScreens(t *testing.T) {
	xvfb(t)
	c, scr, err := openX11()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	if err := randr.Init(c); err != nil {
		t.Skipf("no RandR: %v", err)
	}
	atom := func(name string) xproto.Atom {
		r, err := xproto.InternAtom(c, false, uint16(len(name)), name).Reply()
		if err != nil {
			t.Fatal(err)
		}
		return r.Atom
	}
	// The virtual display starts with one monitor of its own; it makes way for these two.
	if r, err := randr.GetMonitors(c, scr.Root, false).Reply(); err == nil {
		for _, m := range r.Monitors {
			_ = randr.DeleteMonitorChecked(c, scr.Root, m.Name).Check()
		}
	}
	for i, m := range []randr.MonitorInfo{
		{Name: atom("LEFT"), Primary: true, Automatic: false, X: 0, Y: 0, Width: 512, Height: 768},
		{Name: atom("RIGHT"), X: 512, Y: 0, Width: 512, Height: 768},
	} {
		if err := randr.SetMonitorChecked(c, scr.Root, m).Check(); err != nil {
			t.Skipf("the server does not take RandR monitors (%d): %v", i, err)
		}
	}
	// The right half of the desktop is blue, the left red.
	for _, h := range []struct {
		x     int16
		pixel uint32
	}{{0, 0xff0000}, {512, 0x0000ff}} {
		win, _ := xproto.NewWindowId(c)
		if err := xproto.CreateWindowChecked(c, scr.RootDepth, win, scr.Root, h.x, 0, 512, 768, 0, xproto.WindowClassInputOutput, scr.RootVisual,
			xproto.CwBackPixel|xproto.CwOverrideRedirect, []uint32{h.pixel, 1}).Check(); err != nil {
			t.Fatal(err)
		}
		if err := xproto.MapWindowChecked(c, win).Check(); err != nil {
			t.Fatal(err)
		}
	}
	cap, err := NewCapturer()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cap.Close() }()
	mons, _ := cap.Monitors()
	// The display keeps a monitor of its own over the whole desktop; the two made here are found by their place.
	left, right := -1, -1
	for i, m := range mons {
		if m.ID != i {
			t.Fatalf("screen %d has id %d", i, m.ID)
		}
		switch {
		case m.X == 0 && m.W == 512:
			left = i
		case m.X == 512 && m.W == 512:
			right = i
		}
	}
	if left < 0 || right < 0 || !mons[0].Primary {
		t.Fatalf("%+v", mons)
	}
	pixel := func(i int) (b, g, r byte) {
		img := NewImage(mons[i].W, mons[i].H)
		if _, err := cap.Grab(i, img); err != nil {
			t.Fatal(err)
		}
		return img.Pix[0], img.Pix[1], img.Pix[2]
	}
	if b, _, r := pixel(left); r != 0xff || b != 0 {
		t.Errorf("the left screen is not red: %d %d", r, b)
	}
	if b, _, r := pixel(right); b != 0xff || r != 0 {
		t.Errorf("the right screen is not blue: %d %d", r, b)
	}
	inj := NewInjector()
	if inj == nil {
		t.Skip("no XTest")
	}
	defer func() { _ = inj.(*x11Injector).Close() }()
	if err := inj.Inject(qadirect.Input{Type: qadirect.InputMove, X: 100, Y: 50}, mons[right]); err != nil {
		t.Fatal(err)
	}
	if r, err := xproto.QueryPointer(c, scr.Root).Reply(); err != nil || r.RootX != 612 || r.RootY != 50 {
		t.Fatalf("the pointer is at %+v %v, want 612,50", r, err)
	}
}
