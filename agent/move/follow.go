package move

import (
	"context"
	"crypto/ed25519"
	"errors"
	"log/slog"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// RetryAfter is how long a failed move waits before the agent tries the same
// instruction again (ADR-0061: an hour; the server offers a new instruction
// at once on Try again).
const RetryAfter = time.Hour

// Follower carries out the move instructions of heartbeat answers: it checks
// each against the keys the agent trusts, and Mover makes the address check
// and the switch.
type Follower struct {
	DeviceID string
	// Keys returns the job-signing keys the agent trusts; an agent with none
	// refuses every instruction.
	Keys func() agentproto.Keys
	// Mover is the one that checks and switches; its Config names the address
	// the agent is at.
	Mover *Mover
	// EasyPatch moves the EasyPatch agent on the device; nil on a device
	// that cannot have one, which then announces no CapMoveEasyPatch.
	EasyPatch *EasyPatchMover
	// Record is told of each instruction carried out (the instruction log); nil
	// records nothing.
	Record agentproto.InstructionRecorder
	Log    *slog.Logger
	// Now is the clock; nil is time.Now.
	Now func() time.Time

	mu     sync.Mutex
	failed map[string]time.Time
}

func (f *Follower) now() time.Time {
	if f.Now != nil {
		return f.Now()
	}
	return time.Now()
}

func (f *Follower) log() *slog.Logger {
	if f.Log != nil {
		return f.Log
	}
	return slog.New(slog.DiscardHandler)
}

// Caps is what the agent announces in its heartbeat.
func (f *Follower) Caps() []string {
	if f.EasyPatch != nil {
		return []string{agentproto.CapMoveEasyRMM, agentproto.CapMoveEasyPatch}
	}
	return []string{agentproto.CapMoveEasyRMM}
}

// Answered handles a heartbeat answer's move instruction, s, bound to the
// nonce of the request it answers. level is the server's protocol level: an
// answer below 2 cannot carry one. It reports whether the agent switched, and
// must then restart to read its new address.
func (f *Follower) Answered(ctx context.Context, level int, nonce string, s *agentproto.SignedMove) bool {
	if s == nil {
		return false
	}
	if level < 2 {
		f.log().Warn("refused a move instruction from a server that does not speak protocol level 2")
		return false
	}
	var last time.Time
	if prev, ok := f.Mover.Store.LoadAddresses().Previous(); ok {
		last = prev.At
	}
	keys := f.Keys()
	server := f.Mover.Config.Server
	p, err := agentproto.VerifyMove(keys, *s, f.DeviceID, nonce, server, last)
	if errors.Is(err, agentproto.ErrMoveAgent) {
		f.answeredEasyPatch(ctx, nonce, s)
		return false
	}
	if err != nil {
		f.log().Warn("refused a move instruction", "error", err)
		return false
	}
	f.mu.Lock()
	at, tried := f.failed[p.ID]
	f.mu.Unlock()
	if tried && f.now().Sub(at) < RetryAfter {
		return false
	}
	if f.Record != nil {
		f.Record(agentproto.InstructionMove, p.ID, keys.SignerOf(func(k ed25519.PublicKey) bool {
			_, err := agentproto.VerifyMove(k, *s, f.DeviceID, nonce, server, last)
			return err == nil
		}))
	}
	// The check at the new address decides; the instruction only names it.
	if err := f.Mover.MoveAt(ctx, agentproto.MoveInstruction, p.To, p.IssuedAt); err != nil {
		f.log().Warn("a move instruction was not carried out", "to", p.To, "error", err)
		f.mu.Lock()
		if f.failed == nil {
			f.failed = map[string]time.Time{}
		}
		f.failed[p.ID] = f.now()
		f.mu.Unlock()
		return false
	}
	return true
}
