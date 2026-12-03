package quickassist

import (
	"context"
	"fmt"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/agent/client"
	"github.com/paulmataruso/easyrmm/agent/quickassist/direct"
)

// directEngine is the runner's own engine (ADR-0095): it captures the screen,
// encodes what changed, and streams it over a WebSocket the server relays; the
// technician's keys and pointer events come back the same way. There is no
// second program, no download and no listener.
type directEngine struct {
	cap    direct.Capturer
	cancel context.CancelFunc
	ws     *websocket.Conn
	done   chan struct{}
	// fallback is MeshAgent, started when Direct failed before it showed a
	// picture.
	fallback *meshEngine
}

func newDirect() Engine { return &directEngine{} }

func (*directEngine) ID() string { return EngineDirect }

// Prepare makes the capture ready while the technician has not accepted yet;
// it gives nobody any control, and takes no picture.
func (e *directEngine) Prepare(context.Context, *Env) error {
	c, err := direct.NewCapturer()
	if err != nil {
		return err
	}
	e.cap = c
	return nil
}

// Start opens the stream to the server and begins sending pictures when a
// viewer asks. It returns once the stream is open.
func (e *directEngine) Start(ctx context.Context, env *Env) (Ready, error) {
	if e.cap == nil {
		return Ready{}, errUnavailable
	}
	ws, err := env.Client.QADirect(ctx)
	if err != nil {
		return Ready{}, fmt.Errorf("opening the stream to the server: %w", err)
	}
	e.ws = ws
	since := func() int64 { return max(1, time.Since(env.Told).Milliseconds()) }
	steps := client.QAEngineSteps{DirectStartedMs: since()}
	rctx, cancel := context.WithCancel(context.WithoutCancel(ctx))
	e.cancel, e.done = cancel, make(chan struct{})
	shown := false
	go func() {
		defer close(e.done)
		err := direct.Run(rctx, ws, e.cap, direct.NewInjector(), direct.Options{OnFirstFrame: func() {
			shown = true
			steps.DirectFirstFrameMs = since()
			_ = env.Client.QAEngine(rctx, steps)
		}})
		if rctx.Err() != nil || shown {
			return
		}
		// Direct failed before it showed anything: MeshAgent takes over, and
		// the session row says why.
		_, _ = fmt.Fprintf(env.Opts.Out, "The Direct engine stopped (%v). Using MeshAgent instead.\n", err)
		_ = env.Client.QAFallback(rctx, fmt.Sprintf("direct stopped before its first picture (%v)", err))
		e.fallback = &meshEngine{}
		if _, err := e.fallback.Start(rctx, env); err != nil {
			_, _ = fmt.Fprintf(env.Opts.Out, "Remote control is not available for this session: %v\n", err)
		}
	}()
	return Ready{Ref: "direct"}, nil
}

func (e *directEngine) Stop(ctx context.Context) error {
	if e.cancel != nil {
		e.cancel()
		_ = e.ws.CloseNow()
		<-e.done
	}
	if e.cap != nil {
		_ = e.cap.Close()
	}
	if e.fallback != nil {
		return e.fallback.Stop(ctx)
	}
	return nil
}

// Cleanup: Direct leaves nothing behind. A fallback's own residue is reported.
func (e *directEngine) Cleanup(ctx context.Context) []client.QACheck {
	if e.fallback != nil {
		return e.fallback.Cleanup(ctx)
	}
	return nil
}

func (*directEngine) Caps() Capabilities { return Capabilities{Monitors: true, Input: true} }
