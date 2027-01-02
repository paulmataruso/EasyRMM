package direct

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"image/jpeg"
	"sync"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

func paint(img *Image, r Rect, b, g, red byte) {
	for y := r.Y; y < r.Y+r.H; y++ {
		for x := r.X; x < r.X+r.W; x++ {
			o := y*img.Stride + x*4
			img.Pix[o], img.Pix[o+1], img.Pix[o+2], img.Pix[o+3] = b, g, red, 0xff
		}
	}
}

func area(rs []Rect) (n int) {
	for _, r := range rs {
		n += r.W * r.H
	}
	return n
}

func TestFirstPictureIsWholeInBands(t *testing.T) {
	img := NewImage(300, 300)
	rs := NewTiler(60).Dirty(img)
	if area(rs) != 300*300 {
		t.Fatalf("area %d", area(rs))
	}
	for _, r := range rs {
		if r.H > band {
			t.Fatalf("band %+v", r)
		}
	}
}

func TestOnlyWhatChangedIsSent(t *testing.T) {
	img := NewImage(640, 480)
	tl := NewTiler(60)
	tl.Dirty(img)
	if rs := tl.Dirty(img); len(rs) != 0 {
		t.Fatalf("an unchanged picture gave %v", rs)
	}
	paint(img, Rect{100, 70, 10, 10}, 9, 9, 9) // inside one tile
	rs := tl.Dirty(img)
	if len(rs) != 1 || rs[0] != (Rect{64, 64, 64, 64}) {
		t.Fatalf("%v", rs)
	}
	// What was sent is remembered: the same picture is now unchanged.
	if rs := tl.Dirty(img); len(rs) != 0 {
		t.Fatalf("%v", rs)
	}
	// A run of tiles on a row, and the same run below it, are one rectangle.
	paint(img, Rect{128, 0, 200, 70}, 1, 2, 3)
	rs = tl.Dirty(img)
	if len(rs) != 1 || rs[0].X != 128 || rs[0].W != 256 || rs[0].H != 128 {
		t.Fatalf("%v", rs)
	}
}

func TestMostlyChangedIsWhole(t *testing.T) {
	img := NewImage(640, 480)
	tl := NewTiler(60)
	tl.Dirty(img)
	paint(img, Rect{0, 0, 640, 400}, 5, 5, 5)
	if rs := tl.Dirty(img); area(rs) != 640*480 {
		t.Fatalf("area %d", area(rs))
	}
}

func TestEncodedRectanglesDecodeToTheirPicture(t *testing.T) {
	img := NewImage(200, 100)
	paint(img, Rect{0, 0, 200, 100}, 0, 0, 255) // BGRA: red
	tl := NewTiler(80)
	msgs, err := tl.Encode(img, 0, []Rect{{10, 20, 64, 32}})
	if err != nil {
		t.Fatal(err)
	}
	f, err := qadirect.DecodeFrame(msgs[0])
	if err != nil || f.X != 10 || f.Y != 20 || f.W != 64 || f.H != 32 {
		t.Fatalf("%+v %v", f, err)
	}
	if err := qadirect.Check(qadirect.FromRunner, msgs[0]); err != nil {
		t.Fatal(err)
	}
	pic, err := jpeg.Decode(bytes.NewReader(f.Data))
	if err != nil || pic.Bounds().Dx() != 64 || pic.Bounds().Dy() != 32 {
		t.Fatalf("%v", err)
	}
	r, g, b, _ := pic.At(5, 5).RGBA()
	if r>>8 < 200 || g>>8 > 60 || b>>8 > 60 {
		t.Fatalf("not red: %d %d %d", r>>8, g>>8, b>>8)
	}
}

func TestQualityIsClamped(t *testing.T) {
	for in, want := range map[int]int{0: 60, 5: 20, 50: 50, 200: 90} {
		if got := NewTiler(in).Quality; got != want {
			t.Errorf("%d -> %d, want %d", in, got, want)
		}
	}
}

func TestKeysAndCharacters(t *testing.T) {
	if k, ok := KeyFor("KeyA"); !ok || k.Scan != 0x1e || k.Extended {
		t.Fatalf("%+v", k)
	}
	if k, ok := KeyFor("ArrowUp"); !ok || !k.Extended || k.Scan != 0x48 {
		t.Fatalf("%+v", k)
	}
	if _, ok := KeyFor("NoSuchKey"); ok {
		t.Fatal("an unknown key was found")
	}
	if r, ok := Printable("é"); !ok || r != 'é' {
		t.Fatal("é")
	}
	for _, s := range []string{"", "ab", "\n", "\x7f"} {
		if _, ok := Printable(s); ok {
			t.Errorf("%q is not a typed character", s)
		}
	}
}

// fakeConn is the relay's other end, in memory.
type fakeConn struct {
	in  chan []byte
	mu  sync.Mutex
	out [][]byte
	got chan struct{}
}

func newFakeConn() *fakeConn {
	return &fakeConn{in: make(chan []byte, 16), got: make(chan struct{}, 256)}
}

func (c *fakeConn) Read(ctx context.Context) (websocket.MessageType, []byte, error) {
	select {
	case <-ctx.Done():
		return 0, nil, ctx.Err()
	case b := <-c.in:
		return websocket.MessageBinary, b, nil
	}
}

func (c *fakeConn) Write(_ context.Context, _ websocket.MessageType, p []byte) error {
	c.mu.Lock()
	c.out = append(c.out, append([]byte(nil), p...))
	c.mu.Unlock()
	c.got <- struct{}{}
	return nil
}

func (c *fakeConn) messages() [][]byte {
	c.mu.Lock()
	defer c.mu.Unlock()
	return append([][]byte(nil), c.out...)
}

func (c *fakeConn) waitFor(t *testing.T, typ byte, n int) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for {
		k := 0
		for _, m := range c.messages() {
			if m[0] == typ {
				k++
			}
		}
		if k >= n {
			return
		}
		select {
		case <-c.got:
		case <-deadline:
			t.Fatalf("no %d messages of type %d; got %d", n, typ, len(c.messages()))
		}
	}
}

type fakeCapturer struct {
	mu     sync.Mutex
	secure bool
	grabs  int
	fail   error
	color  byte
}

func (f *fakeCapturer) Monitors() ([]qadirect.Monitor, error) {
	return []qadirect.Monitor{{ID: 0, W: 128, H: 128, Primary: true}}, nil
}

func (f *fakeCapturer) Grab(_ int, img *Image) (bool, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.grabs++
	if f.fail != nil {
		return false, f.fail
	}
	paint(img, Rect{0, 0, 128, 128}, f.color, f.color, f.color)
	return true, nil
}

func (f *fakeCapturer) Secure() bool { f.mu.Lock(); defer f.mu.Unlock(); return f.secure }
func (f *fakeCapturer) Close() error { return nil }

func (f *fakeCapturer) set(fn func()) { f.mu.Lock(); fn(); f.mu.Unlock() }

type fakeInjector struct {
	mu  sync.Mutex
	got []qadirect.Input
}

func (f *fakeInjector) Inject(in qadirect.Input, _ qadirect.Monitor) error {
	f.mu.Lock()
	f.got = append(f.got, in)
	f.mu.Unlock()
	return nil
}

func viewerMsg(v qadirect.ViewerControl) []byte {
	b, _ := json.Marshal(v)
	return append([]byte{qadirect.TypeViewer}, b...)
}

func start(t *testing.T, c *fakeConn, cap Capturer, inj Injector, first func()) (stop func(), errc chan error) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	errc = make(chan error, 1)
	go func() { errc <- Run(ctx, c, cap, inj, Options{Interval: 5 * time.Millisecond, OnFirstFrame: first}) }()
	t.Cleanup(cancel)
	return cancel, errc
}

// A runner starts quiet: it says hello and captures nothing until a viewer asks
// for the picture, stops when the viewer leaves, and sends a whole picture again
// when asked.
func TestRunWaitsForAViewer(t *testing.T) {
	c, cap := newFakeConn(), &fakeCapturer{color: 40}
	first := make(chan struct{}, 1)
	start(t, c, cap, nil, func() { first <- struct{}{} })
	c.waitFor(t, qadirect.TypeHello, 1)
	time.Sleep(60 * time.Millisecond)
	cap.mu.Lock()
	n := cap.grabs
	cap.mu.Unlock()
	if n != 0 {
		t.Fatalf("%d grabs before any viewer", n)
	}
	var h qadirect.Hello
	if err := json.Unmarshal(c.messages()[0][1:], &h); err != nil || h.Version != 1 || len(h.Monitors) != 1 || h.Input {
		t.Fatalf("%+v %v", h, err)
	}

	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.waitFor(t, qadirect.TypeFrame, 1)
	select {
	case <-first:
	case <-time.After(time.Second):
		t.Fatal("no first-frame callback")
	}
	// Nothing changes, so nothing more is sent; a refresh sends it all again.
	before := len(c.messages())
	time.Sleep(60 * time.Millisecond)
	if len(c.messages()) != before {
		t.Fatalf("an unchanged screen was sent again")
	}
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.waitFor(t, qadirect.TypeFrame, 2)

	// The viewer leaves: capture stops.
	c.in <- viewerMsg(qadirect.ViewerControl{Pause: true})
	time.Sleep(50 * time.Millisecond)
	cap.mu.Lock()
	g1 := cap.grabs
	cap.mu.Unlock()
	time.Sleep(60 * time.Millisecond)
	cap.mu.Lock()
	g2 := cap.grabs
	cap.mu.Unlock()
	if g2 != g1 {
		t.Fatalf("grabbing went on while paused: %d to %d", g1, g2)
	}
}

func TestRunSaysWhenTheSecureDesktopIsOn(t *testing.T) {
	c, cap := newFakeConn(), &fakeCapturer{}
	start(t, c, cap, nil, nil)
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.waitFor(t, qadirect.TypeFrame, 1)
	c.waitFor(t, qadirect.TypeControl, 1) // the state a viewer that attaches is told
	cap.set(func() { cap.secure = true })
	waitControl(t, c, func(x qadirect.Control) bool { return x.Secure })
	cap.set(func() { cap.secure = false })
	waitControl(t, c, func(x qadirect.Control) bool { return !x.Secure && lastControl(c).Secure == false })
}

func lastControl(c *fakeConn) (ctl qadirect.Control) {
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeControl {
			ctl = qadirect.Control{}
			_ = json.Unmarshal(m[1:], &ctl)
		}
	}
	return ctl
}

// waitControl waits until the latest control message satisfies ok.
func waitControl(t *testing.T, c *fakeConn, ok func(qadirect.Control) bool) {
	t.Helper()
	deadline := time.After(5 * time.Second)
	for !ok(lastControl(c)) {
		select {
		case <-c.got:
		case <-deadline:
			t.Fatalf("the control state never came: %+v", lastControl(c))
		}
	}
}

func TestRunInjectsInputAndIgnoresNonsense(t *testing.T) {
	c, cap, inj := newFakeConn(), &fakeCapturer{}, &fakeInjector{}
	start(t, c, cap, inj, nil)
	c.waitFor(t, qadirect.TypeHello, 1)
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.in <- append([]byte{qadirect.TypeInput}, []byte(`{"t":"kd","code":"KeyA"}`)...)
	c.in <- append([]byte{qadirect.TypeInput}, []byte(`{"t":"mv","m":7,"x":1}`)...) // no such monitor
	c.in <- append([]byte{qadirect.TypeInput}, []byte(`not json`)...)
	c.in <- []byte{99, 1, 2}
	c.in <- append([]byte{qadirect.TypeInput}, []byte(`{"t":"mu","x":5,"y":6,"b":2}`)...)
	deadline := time.Now().Add(5 * time.Second)
	for time.Now().Before(deadline) {
		inj.mu.Lock()
		n := len(inj.got)
		inj.mu.Unlock()
		if n == 2 {
			break
		}
		time.Sleep(10 * time.Millisecond)
	}
	inj.mu.Lock()
	defer inj.mu.Unlock()
	if len(inj.got) != 2 || inj.got[0].Code != "KeyA" || inj.got[1].Button != 2 {
		t.Fatalf("%+v", inj.got)
	}
}

func TestRunEndsWhenCaptureFails(t *testing.T) {
	c, cap := newFakeConn(), &fakeCapturer{fail: errors.New("the screen went away")}
	_, errc := start(t, c, cap, nil, nil)
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	select {
	case err := <-errc:
		if err == nil || err.Error() != "the screen went away" {
			t.Fatalf("%v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Run did not end")
	}
}

func TestViewerChangesTheQuality(t *testing.T) {
	c, cap := newFakeConn(), &fakeCapturer{color: 77}
	start(t, c, cap, nil, nil)
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true, Quality: 25})
	c.waitFor(t, qadirect.TypeFrame, 1)
	low := len(c.messages()[len(c.messages())-1])
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true, Quality: 90})
	c.waitFor(t, qadirect.TypeFrame, 2)
	if high := len(c.messages()[len(c.messages())-1]); high < low {
		t.Fatalf("quality 90 gave %d bytes, quality 25 gave %d", high, low)
	}
}

// resizingCapturer changes its one screen's resolution when grow is called, so
// the session's re-Hello on a resolution change (ADR-0145) can be exercised.
type resizingCapturer struct {
	mu  sync.Mutex
	big bool
}

func (f *resizingCapturer) size() (int, int) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.big {
		return 200, 150
	}
	return 128, 128
}

func (f *resizingCapturer) Monitors() ([]qadirect.Monitor, error) {
	w, h := f.size()
	return []qadirect.Monitor{{ID: 0, W: w, H: h, Primary: true}}, nil
}

func (f *resizingCapturer) Grab(_ int, img *Image) (bool, error) {
	// Paint to the image's own bounds: the capture loop rebuilds the image
	// when the resolution changes, and a grab may land on either size.
	paint(img, Rect{0, 0, img.W, img.H}, 40, 40, 40)
	return true, nil
}

func (f *resizingCapturer) Secure() bool { return false }
func (f *resizingCapturer) Close() error { return nil }
func (f *resizingCapturer) grow()        { f.mu.Lock(); f.big = true; f.mu.Unlock() }

func TestReHelloOnResolutionChange(t *testing.T) {
	c, cap := newFakeConn(), &resizingCapturer{}
	start(t, c, cap, nil, nil)
	c.waitFor(t, qadirect.TypeHello, 1)
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})

	var h qadirect.Hello
	if err := json.Unmarshal(c.messages()[0][1:], &h); err != nil || len(h.Monitors) != 1 || h.Monitors[0].W != 128 {
		t.Fatalf("first hello: %+v %v", h, err)
	}

	// The screen resizes; the runner re-says hello with the new size.
	cap.grow()
	c.waitFor(t, qadirect.TypeHello, 2)
	var last qadirect.Hello
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeHello {
			_ = json.Unmarshal(m[1:], &last)
		}
	}
	if last.Monitors[0].W != 200 || last.Monitors[0].H != 150 {
		t.Fatalf("the re-hello did not carry the new resolution: %+v", last)
	}
}
