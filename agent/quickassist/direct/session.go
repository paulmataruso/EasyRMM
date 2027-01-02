package direct

import (
	"context"
	"encoding/json"
	"fmt"
	"slices"
	"sync"
	"sync/atomic"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/qadirect"
)

// Capturer takes the pictures of the screens. The platform provides one.
type Capturer interface {
	Monitors() ([]qadirect.Monitor, error)
	// Grab fills img with the monitor's new picture. changed is false when
	// the platform has no new picture since the last Grab (img is then
	// untouched, and still what the last Grab put in it).
	Grab(monitor int, img *Image) (changed bool, err error)
	// Secure says the computer shows a Windows security prompt or the lock
	// screen, which this engine can neither see nor drive.
	Secure() bool
	Close() error
}

// Injector puts the technician's keys and pointer events into the user's
// session. m is the monitor the event names.
type Injector interface {
	Inject(in qadirect.Input, m qadirect.Monitor) error
}

// Conn is the runner's end of the relay: *websocket.Conn.
type Conn interface {
	Read(ctx context.Context) (websocket.MessageType, []byte, error)
	Write(ctx context.Context, typ websocket.MessageType, p []byte) error
}

// Options tune a session.
type Options struct {
	// Quality is the JPEG quality; the viewer may change it.
	Quality int
	// Interval is the time between pictures (default 40 ms, 25 a second).
	Interval time.Duration
	// OnFirstFrame is called once, when the first frame has been written
	// after a viewer asked for the picture.
	OnFirstFrame func()
	// Who is named on the border: who is controlling this computer.
	Who string
	// Controls are the user's switches; nil gives a default set.
	Controls *Controls
	// Overlay is the border and bar; nil shows none (tests, and systems
	// that have none yet).
	Overlay Overlay
	// Cursor, Clip and Files are optional abilities of the platform.
	Cursor CursorSource
	Clip   Clipboard
	Files  FileSink
	// Engines are the other engines a technician may switch the session to.
	Engines []string
}

// SwitchError is returned by Run when the technician asked to continue with
// another engine.
type SwitchError struct{ Engine string }

func (e *SwitchError) Error() string { return "the technician asked to use " + e.Engine }

// Run streams the screens over conn and injects what comes back, until ctx
// ends or the connection does. The runner starts quiet: nothing is captured
// until a viewer asks for a picture, and capture stops when the viewer leaves.
func Run(ctx context.Context, conn Conn, cap Capturer, inj Injector, o Options) error {
	ctx, cancel := context.WithCancel(ctx)
	defer cancel()
	mons, err := cap.Monitors()
	if err != nil {
		return err
	}
	ctl := o.Controls
	if ctl == nil {
		ctl = NewControls()
	}
	caps := Caps{Clipboard: o.Clip != nil, Files: o.Files != nil}
	hello, _ := json.Marshal(qadirect.Hello{Version: 1, Monitors: mons, Input: inj != nil, Clipboard: caps.Clipboard, Files: caps.Files, Engines: o.Engines})
	if err := conn.Write(ctx, websocket.MessageBinary, append([]byte{qadirect.TypeHello}, hello...)); err != nil {
		return err
	}
	// A runner starts without a viewer: the first Refresh is the first one.
	st := &state{}
	st.gone.Store(true)
	st.monitor.Store(-1)
	st.quality.Store(clampQ32(o.Quality))
	rd := &reader{conn: conn, st: st, inj: inj, mons: mons, ctl: ctl, o: o, meter: &qadirect.Meter{}, files: map[uint32]PendingFile{}}
	readErr := make(chan error, 1)
	rdDone := make(chan struct{})
	go func() { readErr <- rd.loop(ctx); close(rdDone) }()
	every := o.Interval
	if every <= 0 {
		every = 40 * time.Millisecond
	}
	tickr := time.NewTicker(every)
	defer tickr.Stop()
	tilers := make([]*Tiler, len(mons))
	imgs := make([]*Image, len(mons))
	for i, m := range mons {
		tilers[i], imgs[i] = NewTiler(int(st.quality.Load())), NewImage(m.W, m.H)
	}
	first, secure, shown := true, false, false
	var sent *qadirect.Control
	var lastShape string
	filled := make([]bool, len(mons))
	// The screen's resolution (or the set of screens) can change mid-session.
	// It is re-checked about once a second; on a change the capture is rebuilt
	// and a fresh Hello is sent so the viewer resizes to match (ADR-0145).
	checkEvery := max(1, int(time.Second/every))
	ticks := 0
	defer func() {
		cancel()
		<-rdDone
		if shown {
			o.Overlay.Hide()
		}
		rd.abortFiles()
	}()
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-readErr:
			return err
		case <-tickr.C:
		}
		ticks++
		if ticks%checkEvery == 0 {
			if nm, merr := cap.Monitors(); merr == nil && !slices.Equal(mons, nm) {
				mons = nm
				rd.setMonitors(nm)
				tilers = make([]*Tiler, len(mons))
				imgs = make([]*Image, len(mons))
				for i, m := range mons {
					tilers[i], imgs[i] = NewTiler(int(st.quality.Load())), NewImage(m.W, m.H)
				}
				filled = make([]bool, len(mons))
				if int(st.monitor.Load()) >= len(mons) {
					st.monitor.Store(-1)
				}
				sent, lastShape = nil, ""
				st.refresh.Store(true)
				hb, _ := json.Marshal(qadirect.Hello{Version: 1, Monitors: mons, Input: inj != nil, Clipboard: caps.Clipboard, Files: caps.Files, Engines: o.Engines})
				if err := conn.Write(ctx, websocket.MessageBinary, append([]byte{qadirect.TypeHello}, hb...)); err != nil {
					return err
				}
			}
		}
		// The border is on while a viewer is attached, whatever the user's
		// pause says, so the user can always see and resume.
		if attached := !st.gone.Load(); attached != shown && o.Overlay != nil {
			if attached {
				if err := o.Overlay.Show(o.Who, ctl); err != nil {
					return fmt.Errorf("the \"being controlled\" border could not be shown: %w", err)
				}
			} else {
				o.Overlay.Hide()
			}
			shown = attached
		}
		if st.gone.Load() {
			sent, lastShape = nil, ""
			continue
		}
		sec := secure
		if !ctl.Paused() {
			sec = cap.Secure()
		}
		cur := ctl.State(sec, caps)
		if sent == nil || *sent != cur {
			secure, sent = sec, &cur
			b, _ := json.Marshal(cur)
			if err := conn.Write(ctx, websocket.MessageBinary, append([]byte{qadirect.TypeControl}, b...)); err != nil {
				return err
			}
		}
		if ctl.Paused() {
			continue
		}
		if o.Cursor != nil {
			if sh := o.Cursor.Shape(); sh != lastShape && qadirect.CursorShapes[sh] {
				lastShape = sh
				b, _ := json.Marshal(qadirect.Cursor{Shape: sh})
				if err := conn.Write(ctx, websocket.MessageBinary, append([]byte{qadirect.TypeCursor}, b...)); err != nil {
					return err
				}
			}
		}
		refresh := st.refresh.Swap(false)
		sel := int(st.monitor.Load())
		for i := range mons {
			if sel >= 0 && i != sel {
				continue
			}
			tl := tilers[i]
			tl.Quality = int(st.quality.Load())
			if refresh {
				tl.Reset()
			}
			changed, err := cap.Grab(i, imgs[i])
			if err != nil {
				return err
			}
			if changed {
				filled[i] = true
			}
			if !filled[i] {
				// The platform has not given a first picture yet: ask again.
				if refresh {
					st.refresh.Store(true)
				}
				continue
			}
			if !changed && !refresh {
				continue
			}
			rects := tl.Dirty(imgs[i])
			if len(rects) == 0 {
				continue
			}
			msgs, err := tl.Encode(imgs[i], i, rects)
			if err != nil {
				return err
			}
			for _, m := range msgs {
				if err := conn.Write(ctx, websocket.MessageBinary, m); err != nil {
					return err
				}
			}
			if first {
				first = false
				if o.OnFirstFrame != nil {
					o.OnFirstFrame()
				}
			}
		}
	}
}

func clampQ32(q int) int32 {
	return int32(clampQuality(q)) //nolint:gosec // 20 to 90
}

// state is what the reader tells the capture loop.
type state struct {
	gone    atomic.Bool // no viewer is attached
	refresh atomic.Bool
	quality atomic.Int32
	monitor atomic.Int32 // the one screen sent, or -1 for all
}

// reader takes what the viewer sends: controls, input, clipboard and files.
type reader struct {
	conn  Conn
	st    *state
	inj   Injector
	mu    sync.RWMutex // guards mons, which changes when the screen's resolution does
	mons  []qadirect.Monitor
	ctl   *Controls
	o     Options
	meter *qadirect.Meter
	files map[uint32]PendingFile
}

// monitor returns the monitor at i, or ok=false when i is out of range; the
// read is locked because the capture loop replaces mons on a resolution change.
func (r *reader) monitor(i int) (qadirect.Monitor, bool) {
	r.mu.RLock()
	defer r.mu.RUnlock()
	if i < 0 || i >= len(r.mons) {
		return qadirect.Monitor{}, false
	}
	return r.mons[i], true
}

// setMonitors replaces the screens the reader maps input against.
func (r *reader) setMonitors(m []qadirect.Monitor) {
	r.mu.Lock()
	r.mons = m
	r.mu.Unlock()
}

func (r *reader) send(ctx context.Context, typ byte, v any) error {
	b, _ := json.Marshal(v)
	return r.conn.Write(ctx, websocket.MessageBinary, append([]byte{typ}, b...))
}

func (r *reader) loop(ctx context.Context) error {
	for {
		typ, msg, err := r.conn.Read(ctx)
		if err != nil {
			return err
		}
		// Whatever the server relays, the runner checks again: it trusts no
		// message it did not check itself.
		if typ != websocket.MessageBinary || qadirect.Check(qadirect.FromViewer, msg) != nil {
			continue
		}
		switch msg[0] {
		case qadirect.TypeViewer:
			if err := r.viewer(ctx, msg[1:]); err != nil {
				return err
			}
		case qadirect.TypeInput:
			var in qadirect.Input
			// Nothing is injected while the user has paused or nobody views.
			if r.inj == nil || r.ctl.Paused() || r.st.gone.Load() || json.Unmarshal(msg[1:], &in) != nil {
				continue
			}
			m, ok := r.monitor(in.Monitor)
			if !ok {
				continue
			}
			_ = r.inj.Inject(in, m)
		case qadirect.TypeClipSet:
			// The user's clipboard is written only while the user allows it.
			if r.o.Clip != nil && r.ctl.Clipboard() && !r.st.gone.Load() && len(msg) <= qadirect.MaxClip+1 {
				_, _ = r.meter.ViewerMessage(msg)
				_ = r.o.Clip.SetText(string(msg[1:]))
			}
		case qadirect.TypeFile:
			if err := r.file(ctx, msg); err != nil {
				return err
			}
		}
	}
}

func (r *reader) viewer(ctx context.Context, body []byte) error {
	var v qadirect.ViewerControl
	if json.Unmarshal(body, &v) != nil {
		return nil //nolint:nilerr // a message the runner cannot read is ignored
	}
	if v.Quality != 0 {
		r.st.quality.Store(clampQ32(v.Quality))
	}
	if v.Monitor != nil {
		if _, ok := r.monitor(*v.Monitor); ok && int32(*v.Monitor) != r.st.monitor.Load() { //nolint:gosec // bounded by the number of screens
			r.st.monitor.Store(int32(*v.Monitor)) //nolint:gosec // bounded by the number of screens
			r.st.refresh.Store(true)
		}
	}
	if v.Pause {
		r.st.gone.Store(true)
	}
	if v.Refresh {
		r.st.refresh.Store(true)
		r.st.gone.Store(false)
	}
	if v.ClipGet && r.o.Clip != nil && r.ctl.Clipboard() && !r.st.gone.Load() {
		// The technician asked for it, and the user allows it: the clipboard
		// is never sent unasked.
		if txt, err := r.o.Clip.Text(); err == nil && len(txt) <= qadirect.MaxClip {
			msg := append([]byte{qadirect.TypeClip}, txt...)
			if qadirect.Check(qadirect.FromRunner, msg) == nil {
				_ = r.conn.Write(ctx, websocket.MessageBinary, msg)
			}
		}
	}
	if v.Switch != "" && slices.Contains(r.o.Engines, v.Switch) {
		return &SwitchError{Engine: v.Switch}
	}
	return nil
}

// file takes one file message. A refused or failed file is answered and
// dropped; the session goes on.
func (r *reader) file(ctx context.Context, msg []byte) error {
	reply := func(id uint32, state, detail, path string) error {
		return r.send(ctx, qadirect.TypeFileAck, qadirect.FileStatus{ID: id, State: state, Detail: detail, Path: path})
	}
	refuse := func(id uint32, why string) error {
		if f := r.files[id]; f != nil {
			f.Abort()
			delete(r.files, id)
		}
		return reply(id, "refused", why, "")
	}
	if msg[1] == qadirect.FileBegin {
		b, _ := qadirect.DecodeFileBegin(msg)
		switch {
		case r.o.Files == nil || !r.ctl.Files() || r.st.gone.Load():
			return reply(b.ID, "refused", "The user does not allow files now.", "")
		}
		if _, err := r.meter.ViewerMessage(msg); err != nil {
			return reply(b.ID, "refused", "Too many files or too much data for one session.", "")
		}
		f, err := r.o.Files.Begin(b.Name, b.Size)
		if err != nil {
			return reply(b.ID, "failed", err.Error(), "")
		}
		r.files[b.ID] = f
		return nil
	}
	id, _ := qadirect.FileID(msg)
	f := r.files[id]
	if f == nil {
		return nil
	}
	if !r.ctl.Files() {
		return refuse(id, "The user stopped files.")
	}
	done, err := r.meter.ViewerMessage(msg)
	if err != nil {
		return refuse(id, "The file is larger than it said.")
	}
	switch msg[1] {
	case qadirect.FileChunk:
		if _, err := f.Write(msg[6:]); err != nil {
			f.Abort()
			delete(r.files, id)
			return reply(id, "failed", "The file could not be written: "+err.Error(), "")
		}
	case qadirect.FileEnd:
		delete(r.files, id)
		if done == nil {
			f.Abort()
			return nil
		}
		path, err := f.Commit()
		if err != nil {
			return reply(id, "failed", err.Error(), "")
		}
		return reply(id, "saved", "", path)
	case qadirect.FileAbort:
		f.Abort()
		delete(r.files, id)
	}
	return nil
}

// abortFiles drops what was half received when the session ends.
func (r *reader) abortFiles() {
	for id, f := range r.files {
		f.Abort()
		delete(r.files, id)
	}
}
