package quickassist

import (
	"context"
	"errors"
	"fmt"
	"io"
	"os"
	"os/user"
	"strings"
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
	// closers are the connections and windows the session opened.
	closers []io.Closer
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
	x := direct.Platform()
	if x.Overlay == nil {
		// Control without the "being controlled" border is not allowed.
		x.Close()
		_ = ws.CloseNow()
		return Ready{}, errors.New("the \"being controlled\" border is not available on this system")
	}
	inj := direct.NewInjector()
	e.closers = []io.Closer{closer(x.Close)}
	if c, ok := inj.(io.Closer); ok {
		e.closers = append(e.closers, c)
	}
	opts := direct.Options{Who: resolveBanner(env), Overlay: x.Overlay, Cursor: x.Cursor, Clip: x.Clip, Files: x.Files, OnFirstFrame: func() {
		shown = true
		steps.DirectFirstFrameMs = since()
		_ = env.Client.QAEngine(rctx, steps)
	}}
	if !env.Opts.NoMesh {
		opts.Engines = []string{EngineMesh}
	}
	go func() {
		defer close(e.done)
		err := direct.Run(rctx, ws, e.cap, inj, opts)
		var sw *direct.SwitchError
		switched := errors.As(err, &sw)
		if rctx.Err() != nil || (shown && !switched) {
			return
		}
		// Either Direct failed before it showed anything, or the technician
		// asked for MeshAgent: MeshAgent takes over, and the session row says why.
		reason := fmt.Sprintf("direct stopped before its first picture (%v)", err)
		if switched {
			reason = "the technician chose to try MeshAgent"
			_, _ = fmt.Fprintln(env.Opts.Out, "The technician switched this session to MeshAgent.")
		} else {
			_, _ = fmt.Fprintf(env.Opts.Out, "The Direct engine stopped (%v). Using MeshAgent instead.\n", err)
		}
		// The server must hear it, or it goes on relaying the old engine: asked
		// again a few times, since a busy server may answer "try later".
		for i := range 4 {
			if err := env.Client.QAFallback(rctx, reason); err == nil || rctx.Err() != nil {
				break
			}
			if i < 3 {
				select {
				case <-rctx.Done():
				case <-time.After(time.Second):
				}
			}
		}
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
	for _, c := range e.closers {
		_ = c.Close()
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

func (*directEngine) Caps() Capabilities {
	return Capabilities{Monitors: true, Input: true, Clipboard: true, Files: true}
}

// who is named on the border: the organization whose technician controls the
// computer.
func who(env *Env) string {
	if env.Res != nil && env.Res.Organization != "" {
		return env.Res.Organization + " support"
	}
	return "Remote support"
}

// resolveBanner fills the overlay bar's template (ADR-0145). An empty template
// (or a fetch that failed) uses the default. The variables the runner can fill
// are %technician%/%company%/%organization% (the support organization),
// %user%/%username% (the signed-in user) and %computer%/%hostname%. An unknown
// %name% is left as it is, so a stray percent sign is never mangled.
func resolveBanner(env *Env) string {
	tmpl := strings.TrimSpace(env.Banner)
	if tmpl == "" {
		tmpl = "%technician% is controlling this computer"
	}
	org := who(env)
	company := "your IT provider"
	if env.Res != nil && env.Res.Organization != "" {
		company = env.Res.Organization
	}
	or := func(a, b string) string {
		if strings.TrimSpace(a) != "" {
			return a
		}
		return b
	}
	host, _ := os.Hostname()
	un := ""
	if u, err := user.Current(); err == nil {
		un = or(u.Username, u.Name)
	}
	rep := strings.NewReplacer(
		"%technician%", org,
		"%company%", company,
		"%organization%", company,
		"%user%", or(un, "this user"),
		"%username%", or(un, "this user"),
		"%computer%", or(host, "this computer"),
		"%hostname%", or(host, "this computer"),
	)
	out := strings.TrimSpace(rep.Replace(tmpl))
	return or(out, org)
}

// closer makes a function an io.Closer.
type closer func()

func (f closer) Close() error { f(); return nil }
