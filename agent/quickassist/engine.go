package quickassist

import (
	"context"
	"errors"
	"fmt"
	"time"

	"github.com/paulmataruso/easyrmm/agent/client"
)

// The engines a session can use (ADR-0095). MeshAgent is the default and the
// fallback.
const (
	EngineMesh   = "meshagent"
	EngineDirect = "direct"
)

// Capabilities are what an engine can do in a session. SecureDesktop is false
// for every engine the runner starts as the user: none of them drives a UAC
// prompt or the lock screen (ADR-0095).
type Capabilities struct {
	Monitors      bool
	Clipboard     bool
	Files         bool
	SecureDesktop bool
	Input         bool
}

// Ready is what an engine reports when a controllable desktop exists: its own
// reference and the time of each of its steps.
type Ready struct {
	Ref     string
	Timings map[string]time.Duration
}

// Env is what an engine needs of its session.
type Env struct {
	Client *client.Client
	Opts   Options
	Conf   *confiner
	Dir    string
	Res    *client.QAEnrollResult
	// Allowed is when the user clicked Allow (for the step times).
	Allowed time.Time
	// Told is when the runner heard of the technician's accept; it is zero
	// until then.
	Told time.Time
	// Banner is the overlay bar's template (ADR-0145); empty uses the default.
	Banner string
}

// Engine is one remote-control implementation for a session. The rules every
// engine obeys: nothing is shared before the user's Allow and the technician's
// accept, the session has an identity of its own, child programs are confined,
// and Cleanup says what could not be removed.
type Engine interface {
	ID() string
	// Prepare does what needs no technician (checks, downloads); it must give
	// nobody any control. An error means the engine cannot serve this
	// session and the runner falls back to MeshAgent.
	Prepare(ctx context.Context, env *Env) error
	// Start is called after the accept. It returns once the engine has begun;
	// Ready says what exists by then.
	Start(ctx context.Context, env *Env) (Ready, error)
	// Stop ends control at once.
	Stop(ctx context.Context) error
	// Cleanup reports what Stop could not remove, as failed checks of the
	// session's cleanup report.
	Cleanup(ctx context.Context) []client.QACheck
	Caps() Capabilities
}

// newEngine is the engine with that id; MeshAgent for an id this runner does
// not know (a newer server).
func newEngine(id string) Engine {
	if id == EngineDirect {
		return newDirect()
	}
	return &meshEngine{}
}

// meshEngine is MeshAgent behind the Engine interface: today's code, moved.
type meshEngine struct {
	run  *meshRun
	left []string
	// prepErr is why MeshAgent could not be made ready; Start says it.
	prepErr error
}

func (*meshEngine) ID() string { return EngineMesh }

// Prepare downloads and verifies MeshAgent while the technician has not
// accepted yet, and starts nothing. A failure is kept and said by Start, as the
// session's remote control not being available: MeshAgent has no fallback.
func (e *meshEngine) Prepare(ctx context.Context, env *Env) error {
	if env.Opts.NoMesh || env.Res == nil {
		return nil
	}
	e.run, e.prepErr = prepareMesh(ctx, env.Client, env.Conf, env.Dir, env.Res)
	return nil
}

func (e *meshEngine) Start(ctx context.Context, env *Env) (Ready, error) {
	if e.run == nil && e.prepErr == nil {
		// Not prepared (a fallback from another engine, after the accept).
		if err := e.Prepare(ctx, env); err != nil {
			return Ready{}, err
		}
	}
	// A download that failed while waiting is tried once more now.
	e.retry(ctx, env)
	if e.prepErr != nil {
		return Ready{}, e.prepErr
	}
	if e.run == nil {
		return Ready{}, errUnavailable
	}
	if err := e.run.start(ctx, env.Client, env.Allowed, env.Told); err != nil {
		return Ready{}, err
	}
	return Ready{Ref: e.run.name}, nil
}

// retry prepares again after a failure: the organization's MeshCentral group
// may not have existed yet at the first Quick Assist session, or the download
// was cut off.
func (e *meshEngine) retry(ctx context.Context, env *Env) {
	if e.run == nil && e.prepErr != nil {
		e.run, e.prepErr = prepareMesh(ctx, env.Client, env.Conf, env.Dir, env.Res)
	}
}

func (e *meshEngine) Stop(ctx context.Context) error {
	if e.run == nil {
		return nil
	}
	e.left = e.run.stop(ctx)
	return nil
}

func (e *meshEngine) Cleanup(context.Context) []client.QACheck {
	var out []client.QACheck
	for _, path := range e.left {
		out = append(out, client.QACheck{Name: "registry_key_removed", OK: false, Detail: path})
	}
	return out
}

func (*meshEngine) Caps() Capabilities {
	return Capabilities{Monitors: true, Clipboard: true, Files: true, Input: true}
}

// errUnavailable is a Prepare that finds the engine cannot work here.
var errUnavailable = errors.New("not available on this computer")

// prepareEngine makes the engine the server chose ready, and when it cannot,
// tells the server and the user and uses MeshAgent: the fallback is said, never
// silent.
func prepareEngine(ctx context.Context, env *Env, id string) Engine {
	return prepareWith(ctx, env, newEngine(id))
}

func prepareWith(ctx context.Context, env *Env, e Engine) Engine {
	err := e.Prepare(ctx, env)
	if err == nil {
		return e
	}
	reason := fmt.Sprintf("%s could not start (%v)", e.ID(), err)
	_, _ = fmt.Fprintf(env.Opts.Out, "The remote-control engine %q is not available: %v. Using MeshAgent instead.\n", e.ID(), err)
	_ = env.Client.QAFallback(ctx, reason)
	m := &meshEngine{}
	_ = m.Prepare(ctx, env)
	return m
}
