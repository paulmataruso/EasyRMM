package direct

import (
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"sync"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

type fakeOverlay struct {
	mu    sync.Mutex
	shows int
	hides int
	who   string
	fail  error
	ctl   *Controls
}

func (f *fakeOverlay) Show(who string, c *Controls) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	if f.fail != nil {
		return f.fail
	}
	f.shows++
	f.who, f.ctl = who, c
	return nil
}

func (f *fakeOverlay) Hide() { f.mu.Lock(); f.hides++; f.mu.Unlock() }

func (f *fakeOverlay) counts() (int, int) { f.mu.Lock(); defer f.mu.Unlock(); return f.shows, f.hides }

type fakeClip struct {
	mu   sync.Mutex
	text string
	set  []string
}

func (f *fakeClip) Text() (string, error) { f.mu.Lock(); defer f.mu.Unlock(); return f.text, nil }
func (f *fakeClip) SetText(s string) error {
	f.mu.Lock()
	f.set = append(f.set, s)
	f.mu.Unlock()
	return nil
}
func (f *fakeClip) sets() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	return append([]string(nil), f.set...)
}

type fakeShape struct {
	mu sync.Mutex
	s  string
}

func (f *fakeShape) Shape() string { f.mu.Lock(); defer f.mu.Unlock(); return f.s }
func (f *fakeShape) put(s string)  { f.mu.Lock(); f.s = s; f.mu.Unlock() }
func shapesOf(c *fakeConn) (out []string) {
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeCursor {
			var x qadirect.Cursor
			_ = json.Unmarshal(m[1:], &x)
			out = append(out, x.Shape)
		}
	}
	return out
}

func startWith(t *testing.T, c *fakeConn, cap Capturer, inj Injector, o Options) (cancel func(), errc chan error) {
	t.Helper()
	ctx, cancel := context.WithCancel(context.Background())
	errc = make(chan error, 1)
	o.Interval = 5 * time.Millisecond
	go func() { errc <- Run(ctx, c, cap, inj, o) }()
	t.Cleanup(cancel)
	return cancel, errc
}

func waitUntil(t *testing.T, what string, ok func() bool) {
	t.Helper()
	deadline := time.Now().Add(5 * time.Second)
	for !ok() {
		if time.Now().After(deadline) {
			t.Fatalf("timed out waiting for %s", what)
		}
		time.Sleep(5 * time.Millisecond)
	}
}

func input(s string) []byte { return append([]byte{qadirect.TypeInput}, s...) }

// The border is on while a viewer is attached and off when it leaves and when
// the session ends, and it names who is controlling.
func TestOverlayFollowsTheViewer(t *testing.T) {
	c, ov := newFakeConn(), &fakeOverlay{}
	cancel, errc := startWith(t, c, &fakeCapturer{color: 9}, nil, Options{Overlay: ov, Who: "Acme IT"})
	c.waitFor(t, qadirect.TypeHello, 1)
	if s, _ := ov.counts(); s != 0 {
		t.Fatal("the border showed before a viewer attached")
	}
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	waitUntil(t, "the border", func() bool { s, _ := ov.counts(); return s == 1 })
	if ov.who != "Acme IT" {
		t.Fatalf("named %q", ov.who)
	}
	c.in <- viewerMsg(qadirect.ViewerControl{Pause: true})
	waitUntil(t, "the border to go", func() bool { _, h := ov.counts(); return h == 1 })
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	waitUntil(t, "the border again", func() bool { s, _ := ov.counts(); return s == 2 })
	cancel()
	if err := <-errc; err != nil {
		t.Log(err)
	}
	if _, h := ov.counts(); h != 2 {
		t.Fatalf("the border was not removed when the session ended: %d", h)
	}
}

// Control without the border is not allowed: when it cannot be shown, Run fails.
func TestNoBorderNoControl(t *testing.T) {
	c := newFakeConn()
	_, errc := startWith(t, c, &fakeCapturer{}, &fakeInjector{}, Options{Overlay: &fakeOverlay{fail: errors.New("no desktop")}})
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	select {
	case err := <-errc:
		if err == nil {
			t.Fatal("no error")
		}
	case <-time.After(5 * time.Second):
		t.Fatal("Run went on without a border")
	}
}

// The user's pause stops the picture and the input until the user resumes, and
// the viewer is told.
func TestUserPauseStopsEverything(t *testing.T) {
	c, cap, inj, ctl := newFakeConn(), &fakeCapturer{color: 3}, &fakeInjector{}, NewControls()
	startWith(t, c, cap, inj, Options{Controls: ctl})
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.waitFor(t, qadirect.TypeFrame, 1)
	ctl.SetPaused(true)
	waitControl(t, c, func(x qadirect.Control) bool { return x.Paused })
	time.Sleep(30 * time.Millisecond)
	cap.mu.Lock()
	g1 := cap.grabs
	cap.mu.Unlock()
	c.in <- input(`{"t":"kd","code":"KeyA"}`)
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	time.Sleep(60 * time.Millisecond)
	cap.mu.Lock()
	g2 := cap.grabs
	cap.mu.Unlock()
	if g2 != g1 {
		t.Fatalf("the screen was grabbed while paused: %d to %d", g1, g2)
	}
	inj.mu.Lock()
	n := len(inj.got)
	inj.mu.Unlock()
	if n != 0 {
		t.Fatal("input was injected while paused")
	}
	frames := 0
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeFrame {
			frames++
		}
	}
	ctl.SetPaused(false)
	waitControl(t, c, func(x qadirect.Control) bool { return !x.Paused })
	// After resuming, the whole picture is sent again (the refresh waited).
	waitUntil(t, "a picture after the resume", func() bool {
		k := 0
		for _, m := range c.messages() {
			if m[0] == qadirect.TypeFrame {
				k++
			}
		}
		return k > frames
	})
}

func TestControlsState(t *testing.T) {
	ctl := NewControls()
	if st := ctl.State(true, Caps{Clipboard: true, Files: true}); !st.Secure || st.Paused || !st.Clipboard || !st.Files {
		t.Fatalf("%+v", st)
	}
	if st := ctl.State(false, Caps{}); st.Clipboard || st.Files {
		t.Fatalf("what the system cannot do is not offered: %+v", st)
	}
	ctl.SetClipboard(false)
	ctl.SetFiles(false)
	if ctl.Clipboard() || ctl.Files() {
		t.Fatal("switches did not turn off")
	}
	ctl.SetClipboard(true)
	ctl.SetPaused(true)
	if ctl.Clipboard() {
		t.Fatal("a paused session allows nothing")
	}
	if !ctl.ClipboardOn() || ctl.FilesOn() || ctl.Files() {
		t.Fatal("the switches themselves are not changed by a pause")
	}
}

func TestCursorShapeIsSentOnChange(t *testing.T) {
	c, sh := newFakeConn(), &fakeShape{s: "default"}
	startWith(t, c, &fakeCapturer{}, nil, Options{Cursor: sh})
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	waitUntil(t, "the first shape", func() bool { return len(shapesOf(c)) == 1 })
	sh.put("text")
	waitUntil(t, "text", func() bool { return len(shapesOf(c)) == 2 })
	sh.put("bogus") // a shape the runner may not name is never sent
	sh.put("text")
	time.Sleep(40 * time.Millisecond)
	if got := shapesOf(c); len(got) != 2 || got[1] != "text" {
		t.Fatalf("%v", got)
	}
}

func TestClipboardBothWaysOnlyWhenAllowed(t *testing.T) {
	c, clip, ctl := newFakeConn(), &fakeClip{text: "from the user"}, NewControls()
	startWith(t, c, &fakeCapturer{}, nil, Options{Clip: clip, Controls: ctl})
	c.waitFor(t, qadirect.TypeHello, 1)
	var h qadirect.Hello
	_ = json.Unmarshal(c.messages()[0][1:], &h)
	if !h.Clipboard || h.Files {
		t.Fatalf("%+v", h)
	}
	// Nobody views yet: nothing is read or written.
	c.in <- append([]byte{qadirect.TypeClipSet}, "early"...)
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.in <- viewerMsg(qadirect.ViewerControl{ClipGet: true})
	c.waitFor(t, qadirect.TypeClip, 1)
	var got []byte
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeClip {
			got = m[1:]
		}
	}
	if string(got) != "from the user" {
		t.Fatalf("%q", got)
	}
	c.in <- append([]byte{qadirect.TypeClipSet}, "from the tech"...)
	waitUntil(t, "the clipboard to be set", func() bool { return len(clip.sets()) == 1 })
	if s := clip.sets(); s[0] != "from the tech" {
		t.Fatalf("%v", s)
	}
	// The user forbids the clipboard: neither way works.
	ctl.SetClipboard(false)
	waitControl(t, c, func(x qadirect.Control) bool { return !x.Clipboard })
	c.in <- viewerMsg(qadirect.ViewerControl{ClipGet: true})
	c.in <- append([]byte{qadirect.TypeClipSet}, "again"...)
	time.Sleep(60 * time.Millisecond)
	if n := len(clip.sets()); n != 1 {
		t.Fatalf("the clipboard was written while forbidden: %d", n)
	}
	k := 0
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeClip {
			k++
		}
	}
	if k != 1 {
		t.Fatalf("the clipboard was sent while forbidden: %d", k)
	}
}

func statuses(c *fakeConn) (out []qadirect.FileStatus) {
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeFileAck {
			var s qadirect.FileStatus
			_ = json.Unmarshal(m[1:], &s)
			out = append(out, s)
		}
	}
	return out
}

func TestFilesAreSavedUnderASafeNameAndNeverReplaceOne(t *testing.T) {
	dir := t.TempDir()
	c, ctl := newFakeConn(), NewControls()
	startWith(t, c, &fakeCapturer{}, nil, Options{Files: FolderSink{Dir: dir}, Controls: ctl})
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	send := func(id uint32, name, data string) {
		c.in <- qadirect.EncodeFileBegin(qadirect.FileStart{ID: id, Name: name, Size: int64(len(data))})
		c.in <- qadirect.EncodeFile(qadirect.FileChunk, id, []byte(data))
		c.in <- qadirect.EncodeFile(qadirect.FileEnd, id, nil)
	}
	send(1, "notes.txt", "first")
	send(2, "notes.txt", "second")
	waitUntil(t, "two acks", func() bool { return len(statuses(c)) == 2 })
	st := statuses(c)
	if st[0].State != "saved" || st[1].State != "saved" || st[0].Path == st[1].Path {
		t.Fatalf("%+v", st)
	}
	if b, _ := os.ReadFile(st[0].Path); string(b) != "first" {
		t.Fatalf("%q", b)
	}
	if b, _ := os.ReadFile(filepath.Join(dir, "notes (2).txt")); string(b) != "second" {
		t.Fatalf("%q", b)
	}
	// A name with a path is refused by Check and never reaches the sink; a size
	// that does not match is refused and leaves nothing behind.
	c.in <- qadirect.EncodeFileBegin(qadirect.FileStart{ID: 3, Name: "x", Size: 2})
	c.in <- qadirect.EncodeFile(qadirect.FileChunk, 3, []byte("toolong"))
	waitUntil(t, "a refusal", func() bool { return len(statuses(c)) == 3 })
	if s := statuses(c)[2]; s.State != "refused" {
		t.Fatalf("%+v", s)
	}
	// The user forbids files: a new file is refused.
	ctl.SetFiles(false)
	waitControl(t, c, func(x qadirect.Control) bool { return !x.Files })
	c.in <- qadirect.EncodeFileBegin(qadirect.FileStart{ID: 4, Name: "no.txt", Size: 1})
	waitUntil(t, "a refusal", func() bool { return len(statuses(c)) == 4 })
	if s := statuses(c)[3]; s.State != "refused" || s.ID != 4 {
		t.Fatalf("%+v", s)
	}
	entries, _ := os.ReadDir(dir)
	for _, e := range entries {
		if e.Name() != "notes.txt" && e.Name() != "notes (2).txt" {
			t.Errorf("a stray file was left: %s", e.Name())
		}
	}
}

func TestAFileInFlightIsStoppedWhenTheUserForbidsFiles(t *testing.T) {
	dir := t.TempDir()
	c, ctl := newFakeConn(), NewControls()
	startWith(t, c, &fakeCapturer{}, nil, Options{Files: FolderSink{Dir: dir}, Controls: ctl})
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.in <- qadirect.EncodeFileBegin(qadirect.FileStart{ID: 1, Name: "big.bin", Size: 10})
	c.in <- qadirect.EncodeFile(qadirect.FileChunk, 1, []byte("abc"))
	time.Sleep(30 * time.Millisecond)
	ctl.SetFiles(false)
	c.in <- qadirect.EncodeFile(qadirect.FileChunk, 1, []byte("defghij"))
	waitUntil(t, "a refusal", func() bool { return len(statuses(c)) == 1 })
	if s := statuses(c)[0]; s.State != "refused" {
		t.Fatalf("%+v", s)
	}
	if entries, _ := os.ReadDir(dir); len(entries) != 0 {
		t.Fatalf("what was received was kept: %v", entries)
	}
}

func TestHalfReceivedFilesAreRemovedWhenTheSessionEnds(t *testing.T) {
	dir := t.TempDir()
	c := newFakeConn()
	cancel, errc := startWith(t, c, &fakeCapturer{}, nil, Options{Files: FolderSink{Dir: dir}})
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true})
	c.in <- qadirect.EncodeFileBegin(qadirect.FileStart{ID: 1, Name: "half.bin", Size: 10})
	c.in <- qadirect.EncodeFile(qadirect.FileChunk, 1, []byte("abc"))
	waitUntil(t, "a part file", func() bool { e, _ := os.ReadDir(dir); return len(e) == 1 })
	cancel()
	if err := <-errc; err != nil {
		t.Log(err)
	}
	if e, _ := os.ReadDir(dir); len(e) != 0 {
		t.Fatalf("%v", e)
	}
}

func TestOnlyTheChosenScreenIsSent(t *testing.T) {
	c := newFakeConn()
	cap := &twoScreens{}
	startWith(t, c, cap, nil, Options{})
	zero := 0
	c.in <- viewerMsg(qadirect.ViewerControl{Refresh: true, Monitor: &zero})
	c.waitFor(t, qadirect.TypeFrame, 1)
	for _, m := range c.messages() {
		if m[0] == qadirect.TypeFrame && m[1] != 0 {
			t.Fatalf("a frame of screen %d", m[1])
		}
	}
	one := 1
	c.in <- viewerMsg(qadirect.ViewerControl{Monitor: &one})
	waitUntil(t, "screen 1", func() bool {
		for _, m := range c.messages() {
			if m[0] == qadirect.TypeFrame && m[1] == 1 {
				return true
			}
		}
		return false
	})
	bad := 9 // out of range: the choice stays
	c.in <- viewerMsg(qadirect.ViewerControl{Monitor: &bad})
}

type twoScreens struct{}

func (*twoScreens) Monitors() ([]qadirect.Monitor, error) {
	return []qadirect.Monitor{{ID: 0, W: 64, H: 64, Primary: true}, {ID: 1, X: 64, W: 64, H: 64}}, nil
}
func (*twoScreens) Grab(_ int, img *Image) (bool, error) {
	paint(img, Rect{0, 0, 64, 64}, 7, 7, 7)
	return true, nil
}
func (*twoScreens) Secure() bool { return false }
func (*twoScreens) Close() error { return nil }

func TestSwitchEndsRunWithTheEngine(t *testing.T) {
	c := newFakeConn()
	_, errc := startWith(t, c, &fakeCapturer{}, nil, Options{Engines: []string{"meshagent"}})
	c.waitFor(t, qadirect.TypeHello, 1)
	var h qadirect.Hello
	_ = json.Unmarshal(c.messages()[0][1:], &h)
	if len(h.Engines) != 1 || h.Engines[0] != "meshagent" {
		t.Fatalf("%+v", h)
	}
	c.in <- viewerMsg(qadirect.ViewerControl{Switch: "nonsense"}) // not offered: ignored
	c.in <- viewerMsg(qadirect.ViewerControl{Switch: "meshagent"})
	select {
	case err := <-errc:
		var sw *SwitchError
		if !errors.As(err, &sw) || sw.Engine != "meshagent" {
			t.Fatalf("%v", err)
		}
	case <-time.After(5 * time.Second):
		t.Fatal("no switch")
	}
}

func TestFolderSinkRefusesBadNamesAndSizes(t *testing.T) {
	s := FolderSink{Dir: filepath.Join(t.TempDir(), "in")}
	if _, err := s.Begin("../x", 1); err == nil {
		t.Error("a path was taken")
	}
	if _, err := s.Begin("x", qadirect.MaxFileSize+1); err == nil {
		t.Error("a huge file was taken")
	}
	f, err := s.Begin("a.tar.gz", 1)
	if err != nil {
		t.Fatal(err)
	}
	_, _ = f.Write([]byte("z"))
	p, err := f.Commit()
	if err != nil || filepath.Base(p) != "a.tar.gz" {
		t.Fatal(p, err)
	}
	if _, err := f.Commit(); err == nil {
		t.Error("a second commit worked")
	}
	f.Abort() // after a commit: no effect
	if _, err := os.Stat(p); err != nil {
		t.Error("abort removed a committed file")
	}
}

func TestDefaultFolderIsUnderDownloads(t *testing.T) {
	if d := DefaultFolder(); filepath.Base(d) != "EasyRMM Quick Assist" || filepath.Base(filepath.Dir(d)) != "Downloads" {
		t.Fatal(d)
	}
}
