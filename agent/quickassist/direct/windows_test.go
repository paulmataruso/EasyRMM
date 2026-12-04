//go:build windows

package direct

import (
	"os"
	"testing"
	"unsafe"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// SendInput takes the size of an INPUT structure, 40 bytes on 64-bit Windows
// and 28 on 32-bit; a wrong size makes every event fail.
func TestInputStructuresHaveWindowsSize(t *testing.T) {
	want := uintptr(40)
	if unsafe.Sizeof(uintptr(0)) == 4 {
		want = 28
	}
	if got := unsafe.Sizeof(mouseEvent{}); got != want {
		t.Errorf("mouse INPUT is %d bytes, want %d", got, want)
	}
	if got := unsafe.Sizeof(keyEvent{}); got != want {
		t.Errorf("keyboard INPUT is %d bytes, want %d", got, want)
	}
}

func TestMonitorsAreListed(t *testing.T) {
	m, err := monitors()
	if err != nil {
		t.Skipf("no screen in this session: %v", err)
	}
	if !m[0].Primary || m[0].W <= 0 || m[0].H <= 0 {
		t.Fatalf("%+v", m)
	}
}

func grabOnce(t *testing.T, c Capturer) {
	t.Helper()
	m, err := c.Monitors()
	if err != nil {
		t.Fatal(err)
	}
	img := NewImage(m[0].W, m[0].H)
	// A duplication gives its first picture a moment after it starts.
	for range 50 {
		changed, err := c.Grab(0, img)
		if err != nil {
			t.Fatal(err)
		}
		if changed {
			if len(NewTiler(60).Dirty(img)) == 0 {
				t.Fatal("no rectangles")
			}
			return
		}
	}
	// A duplication reports only a screen that changed; a runner whose screen
	// stays still gives none.
	t.Skip("the screen did not change, so the duplication gave no picture")
}

func TestGDIGrabsTheScreen(t *testing.T) {
	g, err := newGDI()
	if err != nil {
		t.Skipf("no screen in this session: %v", err)
	}
	defer func() { _ = g.Close() }()
	grabOnce(t, g)
}

func TestDXGIGrabsTheScreenWhereItWorks(t *testing.T) {
	d, err := newDXGI()
	if err != nil {
		t.Skipf("desktop duplication is not available here (GDI is used): %v", err)
	}
	defer func() { _ = d.Close() }()
	grabOnce(t, d)
}

func TestNewCapturerAlwaysGivesOneWhenThereIsAScreen(t *testing.T) {
	c, err := NewCapturer()
	if err != nil {
		t.Skipf("no screen in this session: %v", err)
	}
	_ = c.Close()
}

func TestInjectRefusesWhatItDoesNotKnow(t *testing.T) {
	inj := newInjector()
	m, err := monitors()
	if err != nil {
		t.Skip("no screen in this session")
	}
	for _, in := range []struct{ typ, code string }{{"zz", ""}, {"kd", "NoSuchKey"}} {
		if err := inj.Inject(inputOf(in.typ, in.code), m[0]); err == nil {
			t.Errorf("%v was injected", in)
		}
	}
}

// With EASYRMM_QA_INTERACTIVE_TEST set, in a session that has a desktop, a mouse
// move really moves the pointer.
func TestMouseMoveMovesThePointer(t *testing.T) {
	if os.Getenv("EASYRMM_QA_INTERACTIVE_TEST") == "" {
		t.Skip("set EASYRMM_QA_INTERACTIVE_TEST in a session with a desktop")
	}
	m, err := monitors()
	if err != nil {
		t.Fatal(err)
	}
	inj := newInjector()
	x, y := m[0].W/3, m[0].H/4
	if err := inj.Inject(inputOf("mv", ""), m[0]); err != nil {
		t.Fatal(err)
	}
	in := inputOf("mv", "")
	in.X, in.Y = x, y
	if err := inj.Inject(in, m[0]); err != nil {
		t.Fatal(err)
	}
	px, py := cursorPos(t)
	if abs(px-(m[0].X+x)) > 2 || abs(py-(m[0].Y+y)) > 2 {
		t.Fatalf("the pointer is at %d,%d, want about %d,%d", px, py, m[0].X+x, m[0].Y+y)
	}
}

func abs(v int) int {
	if v < 0 {
		return -v
	}
	return v
}

func cursorPos(t *testing.T) (int, int) {
	t.Helper()
	var p struct{ x, y int32 }
	r, _, err := user32.NewProc("GetCursorPos").Call(uintptr(unsafe.Pointer(&p)))
	if r == 0 {
		t.Fatalf("GetCursorPos: %v", err)
	}
	return int(p.x), int(p.y)
}

func inputOf(typ, code string) qadirect.Input { return qadirect.Input{Type: typ, Code: code} }
