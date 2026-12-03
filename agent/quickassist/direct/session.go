package direct

import (
	"context"
	"encoding/json"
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
}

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
	hello, _ := json.Marshal(qadirect.Hello{Version: 1, Monitors: mons, Input: inj != nil})
	if err := conn.Write(ctx, websocket.MessageBinary, append([]byte{qadirect.TypeHello}, hello...)); err != nil {
		return err
	}
	// A runner starts paused: the first Refresh is the first viewer.
	st := &state{}
	st.paused.Store(true)
	st.quality.Store(int32(clampQuality(o.Quality))) //nolint:gosec // 20 to 90
	readErr := make(chan error, 1)
	go func() { readErr <- readLoop(ctx, conn, st, inj, mons) }()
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
	first, secure := true, false
	filled := make([]bool, len(mons))
	for {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case err := <-readErr:
			return err
		case <-tickr.C:
		}
		if st.paused.Load() {
			continue
		}
		if sec := cap.Secure(); sec != secure {
			secure = sec
			b, _ := json.Marshal(qadirect.Control{Secure: sec})
			if err := conn.Write(ctx, websocket.MessageBinary, append([]byte{qadirect.TypeControl}, b...)); err != nil {
				return err
			}
		}
		refresh := st.refresh.Swap(false)
		for i := range mons {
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

// state is what the reader tells the capture loop.
type state struct {
	paused  atomic.Bool
	refresh atomic.Bool
	quality atomic.Int32
}

func readLoop(ctx context.Context, conn Conn, st *state, inj Injector, mons []qadirect.Monitor) error {
	for {
		typ, msg, err := conn.Read(ctx)
		if err != nil {
			return err
		}
		if typ != websocket.MessageBinary || len(msg) == 0 {
			continue
		}
		switch msg[0] {
		case qadirect.TypeViewer:
			var v qadirect.ViewerControl
			if json.Unmarshal(msg[1:], &v) != nil {
				continue
			}
			if v.Quality != 0 {
				st.quality.Store(int32(clampQuality(v.Quality))) //nolint:gosec // 20 to 90
			}
			if v.Pause {
				st.paused.Store(true)
			}
			if v.Refresh {
				st.refresh.Store(true)
				st.paused.Store(false)
			}
		case qadirect.TypeInput:
			var in qadirect.Input
			if inj == nil || json.Unmarshal(msg[1:], &in) != nil || in.Monitor < 0 || in.Monitor >= len(mons) {
				continue
			}
			_ = inj.Inject(in, mons[in.Monitor])
		}
	}
}
