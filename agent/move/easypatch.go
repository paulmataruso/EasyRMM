package move

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// EasyPatchMover moves the EasyPatch agent on the device to another address
// (ADR-0061, slice 2). It does what Mover does for EasyRMM's own agent: the
// address first confirms itself to EasyRMM's agent with a signature by a job
// key the agent trusts, because the EasyPatch agent believes any party that
// answers TLS for its address; only then does the EasyPatch agent's own
// `set-server` run, which checks in with the engine there before it writes
// anything.
type EasyPatchMover struct {
	// Status is the EasyPatch agent's status as the inventory reads it, nil
	// when it is not installed.
	Status func(ctx context.Context) *agentproto.EasyPatchAgent
	// SetServer runs the EasyPatch agent's `set-server`.
	SetServer func(ctx context.Context, to string) error
	// Check is Mover.Check: nil when address confirmed itself.
	Check func(ctx context.Context, address string) error
	// Report tells the server at address what happened; Server is the
	// address EasyRMM's agent is at, where it is told.
	Report func(ctx context.Context, address string, r agentproto.MoveReport) error
	Server func() string
	// Busy and Poll are as in Mover: a switch waits for running work.
	Busy func() bool
	Poll time.Duration
	// Finished is called after the EasyPatch agent changed address, to report
	// the inventory again.
	Finished func()
	Log      *slog.Logger
}

// Address is the address the EasyPatch agent is at, and whether it can
// change it. Empty when it is not enrolled or not installed.
func (m *EasyPatchMover) Address(ctx context.Context) (string, bool) {
	if m.Status == nil {
		return "", false
	}
	st := m.Status(ctx)
	if st == nil || st.Status != "Active" {
		return "", false
	}
	a, err := agentproto.MoveTarget(st.ServerURL)
	if err != nil {
		return "", false
	}
	for _, c := range st.Capabilities {
		if c == agentproto.EasyPatchCapSetServer {
			return a, true
		}
	}
	return a, false
}

// Move checks the address to and, if it confirms itself, has the EasyPatch
// agent switch to it. A failure leaves it where it was and is reported as
// the kind of change that was tried.
func (m *EasyPatchMover) Move(ctx context.Context, kind, to string) error {
	from, can := m.Address(ctx)
	if from == "" {
		return errors.New("the EasyPatch agent is not enrolled on this device")
	}
	if !can {
		return errors.New("this EasyPatch agent cannot change its address yet; update it first")
	}
	target, err := agentproto.MoveTarget(to)
	if err != nil {
		return err
	}
	if from == target {
		return ErrSame
	}
	if err := m.Check(ctx, target); err != nil {
		err = fmt.Errorf("%s did not confirm that it is this agent's server: %w", target, err)
		m.report(ctx, agentproto.MoveReport{Kind: kind, From: from, To: target, Error: err.Error()})
		return err
	}
	if err := m.waitIdle(ctx); err != nil {
		return err
	}
	if err := m.SetServer(ctx, target); err != nil {
		m.report(ctx, agentproto.MoveReport{Kind: kind, From: from, To: target, Error: err.Error()})
		return err
	}
	m.log().Info("the EasyPatch agent's server address changed", "kind", kind, "from", from, "to", target)
	m.report(ctx, agentproto.MoveReport{Kind: kind, From: from, To: target, Moved: true})
	if m.Finished != nil {
		m.Finished()
	}
	return nil
}

func (m *EasyPatchMover) waitIdle(ctx context.Context) error {
	return (&Mover{Busy: m.Busy, Poll: m.Poll}).waitIdle(ctx)
}

// report is Mover.report for a report about the EasyPatch agent, sent to the
// address EasyRMM's agent is at.
func (m *EasyPatchMover) report(ctx context.Context, r agentproto.MoveReport) {
	if m.Report == nil || m.Server == nil {
		return
	}
	r.Agent = agentproto.MoveAgentEasyPatch
	(&Mover{Report: m.Report, Log: m.Log}).report(ctx, m.Server(), r)
}

func (m *EasyPatchMover) log() *slog.Logger {
	if m.Log != nil {
		return m.Log
	}
	return slog.New(slog.DiscardHandler)
}
