//go:build linux

package direct

import (
	"bufio"
	"errors"
	"os"
	"os/exec"
	"strings"
	"testing"

	"github.com/jezek/xgb/xproto"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// xvfb starts a virtual X server for the test and points DISPLAY at it; the
// test is skipped where Xvfb is not installed.
func xvfb(t *testing.T) {
	t.Helper()
	path, err := exec.LookPath("Xvfb")
	if err != nil {
		t.Skip("Xvfb is not installed")
	}
	r, w, err := os.Pipe()
	if err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(path, "-displayfd", "3", "-screen", "0", "1024x768x24", "-nolisten", "tcp")
	cmd.ExtraFiles = []*os.File{w}
	if err := cmd.Start(); err != nil {
		t.Skipf("Xvfb did not start: %v", err)
	}
	_ = w.Close()
	t.Cleanup(func() { _ = cmd.Process.Kill(); _ = cmd.Wait(); _ = r.Close() })
	line, err := bufio.NewReader(r).ReadString('\n')
	if err != nil {
		t.Skipf("Xvfb gave no display: %v", err)
	}
	t.Setenv("DISPLAY", ":"+strings.TrimSpace(line))
	t.Setenv("XDG_SESSION_TYPE", "x11")
}

func TestX11CaptureAndInput(t *testing.T) {
	xvfb(t)
	cap, err := NewCapturer()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cap.Close() }()
	mons, _ := cap.Monitors()
	if len(mons) != 1 || mons[0].W != 1024 || mons[0].H != 768 || !mons[0].Primary {
		t.Fatalf("%+v", mons)
	}
	img := NewImage(mons[0].W, mons[0].H)
	if ok, err := cap.Grab(0, img); err != nil || !ok {
		t.Fatal(ok, err)
	}
	if cap.Secure() {
		t.Fatal("X11 has no secure desktop")
	}
	if _, err := cap.Grab(3, img); err == nil {
		t.Fatal("a screen that is not there")
	}

	inj := NewInjector()
	if inj == nil {
		t.Skip("no XTest on this server")
	}
	defer func() { _ = inj.(*x11Injector).Close() }()
	if err := inj.Inject(qadirect.Input{Type: qadirect.InputMove, X: 300, Y: 200}, mons[0]); err != nil {
		t.Fatal(err)
	}
	c, scr, err := openX11()
	if err != nil {
		t.Fatal(err)
	}
	defer c.Close()
	pointer := func() (int, int) {
		r, err := xproto.QueryPointer(c, scr.Root).Reply()
		if err != nil {
			t.Fatal(err)
		}
		return int(r.RootX), int(r.RootY)
	}
	if x, y := pointer(); x != 300 || y != 200 {
		t.Fatalf("the pointer is at %d,%d", x, y)
	}
	if err := inj.Inject(qadirect.Input{Type: qadirect.InputKeyDown, Code: "KeyA"}, mons[0]); err != nil {
		t.Fatal(err)
	}
	if err := inj.Inject(qadirect.Input{Type: qadirect.InputKeyUp, Code: "KeyA"}, mons[0]); err != nil {
		t.Fatal(err)
	}
	if err := inj.Inject(qadirect.Input{Type: qadirect.InputKeyDown, Char: "é"}, mons[0]); err != nil {
		t.Logf("a layout without é: %v", err)
	}
	for _, in := range []qadirect.Input{
		{Type: qadirect.InputDown, X: 5, Y: 5, Button: 2}, {Type: qadirect.InputUp, X: 5, Y: 5, Button: 2},
		{Type: qadirect.InputWheel, DY: 120, DX: -120}, {Type: qadirect.InputKeyDown, Code: "ArrowUp"},
	} {
		if err := inj.Inject(in, mons[0]); err != nil {
			t.Errorf("%+v: %v", in, err)
		}
	}
	if err := inj.Inject(qadirect.Input{Type: qadirect.InputKeyDown, Code: "NoSuchKey"}, mons[0]); err == nil {
		t.Error("an unknown key was injected")
	}
	if err := inj.Inject(qadirect.Input{Type: "zz"}, mons[0]); err == nil {
		t.Error("an unknown event was injected")
	}
}

// The border names who controls, has the user's switches, and the technician
// cannot click the bar.
func TestX11OverlayAndItsProtectedBar(t *testing.T) {
	xvfb(t)
	ov, ctl := NewOverlay(), NewControls()
	if err := ov.Show("Acme IT support", ctl); err != nil {
		t.Fatal(err)
	}
	r := protected.Load()
	if r == nil || r.right-r.left != x11BarW {
		t.Fatalf("%+v", r)
	}
	mid := qadirect.Monitor{W: 1024, H: 768}
	if !insideProtected(r.left+10, r.top+10) || insideProtected(r.left-5, r.top+10) {
		t.Fatal("the protected rectangle is wrong")
	}
	if inj := NewInjector(); inj != nil {
		defer func() { _ = inj.(*x11Injector).Close() }()
		if err := inj.Inject(qadirect.Input{Type: qadirect.InputDown, X: r.left + 10, Y: r.top + 10}, mid); err == nil {
			t.Error("the technician clicked the user's bar")
		}
		if err := inj.Inject(qadirect.Input{Type: qadirect.InputMove, X: r.left + 10, Y: r.top + 10}, mid); err != nil {
			t.Errorf("moving over the bar is allowed: %v", err)
		}
	}
	// A click on the pause button, as the user would make it.
	s := ov.(*x11Overlay).state
	b := s.buttons[0]
	s.click(b[0]+3, b[1]+3)
	if !ctl.Paused() {
		t.Fatal("the pause button did nothing")
	}
	s.click(s.buttons[1][0]+3, s.buttons[1][1]+3)
	s.click(s.buttons[2][0]+3, s.buttons[2][1]+3)
	if ctl.ClipboardOn() || ctl.FilesOn() {
		t.Fatal("the switches did not turn off")
	}
	s.click(2, 2) // outside every button
	// The windows exist on the display until Hide.
	c, scr, _ := openX11()
	defer c.Close()
	tree := func() int {
		r, err := xproto.QueryTree(c, scr.Root).Reply()
		if err != nil {
			t.Fatal(err)
		}
		return int(r.ChildrenLen)
	}
	if n := tree(); n < 5 {
		t.Fatalf("%d windows", n)
	}
	ov.Hide()
	ov.Hide() // twice is harmless
	if protected.Load() != nil {
		t.Fatal("the bar is still protected")
	}
	if n := tree(); n != 0 {
		t.Fatalf("%d windows left", n)
	}
	// Shown again after a Hide.
	if err := ov.Show("x", ctl); err != nil {
		t.Fatal(err)
	}
	if err := ov.Show("x", ctl); err != nil {
		t.Fatal(err) // showing twice is harmless
	}
	ov.Hide()
}

func TestX11ClipboardBothWays(t *testing.T) {
	xvfb(t)
	a, b := NewClipboard(), NewClipboard()
	if a == nil || b == nil {
		t.Fatal("no clipboard")
	}
	defer func() { _ = a.(*x11Clipboard).Close(); _ = b.(*x11Clipboard).Close() }()
	if err := a.SetText("héllo\r\nworld"); err != nil {
		t.Fatal(err)
	}
	// B asks the owner, which is another connection: the real protocol.
	got, err := b.Text()
	if err != nil || got != "héllo\nworld" {
		t.Fatalf("%q %v", got, err)
	}
	// The owner reads its own text back.
	if got, _ := a.Text(); got != "héllo\r\nworld" {
		t.Fatalf("%q", got)
	}
	if err := a.SetText(strings.Repeat("x", x11ClipMax+1)); err == nil {
		t.Fatal("text over the limit was taken")
	}
	// Nobody owns the clipboard: empty text, not an error that hangs.
	_ = a.(*x11Clipboard).Close()
	bx := b.(*x11Clipboard)
	waitUntil(t, "the owner to go", func() bool {
		r, err := xproto.GetSelectionOwner(bx.c, bx.atoms.clipboard).Reply()
		return err == nil && r.Owner == 0
	})
	got, err = b.Text()
	if err != nil || got != "" {
		t.Fatalf("%q %v", got, err)
	}
}

func TestX11CursorShape(t *testing.T) {
	xvfb(t)
	cs := NewCursorSource()
	if cs == nil {
		t.Skip("no XFixes")
	}
	defer func() { _ = cs.(*x11Cursor).Close() }()
	if s := cs.Shape(); !qadirect.CursorShapes[s] {
		t.Fatalf("%q", s)
	}
	for name, want := range map[string]string{"xterm": "text", "hand2": "pointer", "nonsense": ""} {
		if got := cursorNames[name]; got != want {
			t.Errorf("%s: %q, want %q", name, got, want)
		}
	}
	for _, v := range cursorNames {
		if !qadirect.CursorShapes[v] {
			t.Errorf("%q is not a shape the relay carries", v)
		}
	}
}

func TestX11KeyCodes(t *testing.T) {
	if c, ok := x11KeyCode(Key{Scan: 0x1e}); !ok || c != 38 { // evdev A (30) + 8
		t.Fatalf("%d %v", c, ok)
	}
	if c, ok := x11KeyCode(Key{Scan: 0x48, Extended: true}); !ok || c != 111 { // KEY_UP (103) + 8
		t.Fatalf("%d %v", c, ok)
	}
	if _, ok := x11KeyCode(Key{Scan: 0x99}); ok {
		t.Fatal("a scan code past the table")
	}
	if _, ok := x11KeyCode(Key{Scan: 0x77, Extended: true}); ok {
		t.Fatal("an extended key without a code")
	}
	for name, k := range keys {
		if _, ok := x11KeyCode(k); !ok {
			t.Errorf("%s has no X key code", name)
		}
	}
}

func TestWaylandIsRefusedWithItsReason(t *testing.T) {
	t.Setenv("XDG_SESSION_TYPE", "wayland")
	t.Setenv("DISPLAY", ":0")
	if _, err := NewCapturer(); !errors.Is(err, ErrWayland) {
		t.Fatalf("%v", err)
	}
	if !strings.Contains(ErrWayland.Error(), "portal") {
		t.Fatal("the reason is not said")
	}
	t.Setenv("XDG_SESSION_TYPE", "x11")
	t.Setenv("DISPLAY", "")
	if _, err := NewCapturer(); err == nil || errors.Is(err, ErrWayland) {
		t.Fatalf("%v", err)
	}
	t.Setenv("DISPLAY", "unix:/nonexistent/x")
	if _, err := NewCapturer(); err == nil {
		t.Fatal("a display that is not there")
	}
}

// The whole engine on a real X server: the session runs with the platform's
// own capture, border, cursor and clipboard.
func TestX11SessionEndToEnd(t *testing.T) {
	xvfb(t)
	cap, err := NewCapturer()
	if err != nil {
		t.Fatal(err)
	}
	defer func() { _ = cap.Close() }()
	x := Platform()
	defer x.Close()
	if x.Overlay == nil || x.Clip == nil {
		t.Fatal("the platform's abilities are missing")
	}
	inj := NewInjector()
	c := newFakeConn()
	startWith(t, c, cap, inj, Options{Who: "Acme", Overlay: x.Overlay, Cursor: x.Cursor, Clip: x.Clip, Files: x.Files})
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.waitFor(t, qadirect.TypeFrame, 1)
	waitUntil(t, "the border", func() bool { return protected.Load() != nil })
	c.in <- viewerMsg(qadirect.ViewerControl{Pause: true})
	waitUntil(t, "the border to go", func() bool { return protected.Load() == nil })
}
