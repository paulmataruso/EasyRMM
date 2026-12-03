package move

import (
	"context"
	"crypto/ed25519"
	"errors"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// answeredEasyPatch handles an instruction for the EasyPatch agent (ADR-0061,
// slice 2): the same checks, with From the address that agent is at. Order is
// kept by From alone: an instruction for an address the EasyPatch agent has
// left no longer matches, and one for another request fails the nonce. The
// move does not restart EasyRMM's agent, so the heartbeat loop goes on.
func (f *Follower) answeredEasyPatch(ctx context.Context, nonce string, s *agentproto.SignedMove) {
	if f.EasyPatch == nil {
		f.log().Warn("refused a move instruction for the EasyPatch agent: this agent does not move it")
		return
	}
	from, _ := f.EasyPatch.Address(ctx)
	keys := f.Keys()
	p, err := agentproto.VerifyMoveFor(agentproto.MoveAgentEasyPatch, keys, *s, f.DeviceID, nonce, from, time.Time{})
	if err != nil {
		f.log().Warn("refused a move instruction for the EasyPatch agent", "error", err)
		return
	}
	f.mu.Lock()
	at, tried := f.failed[p.ID]
	f.mu.Unlock()
	if tried && f.now().Sub(at) < RetryAfter {
		return
	}
	if f.Record != nil {
		f.Record(agentproto.InstructionMove, p.ID, keys.SignerOf(func(k ed25519.PublicKey) bool {
			_, err := agentproto.VerifyMoveFor(agentproto.MoveAgentEasyPatch, k, *s, f.DeviceID, nonce, from, time.Time{})
			return err == nil
		}))
	}
	if err := f.EasyPatch.Move(ctx, agentproto.MoveInstruction, p.To); err != nil {
		f.log().Warn("a move instruction for the EasyPatch agent was not carried out", "to", p.To, "error", err)
		f.mu.Lock()
		if f.failed == nil {
			f.failed = map[string]time.Time{}
		}
		f.failed[p.ID] = f.now()
		f.mu.Unlock()
	}
}

// FollowEasyPatch moves the EasyPatch agent to the agent's own address when it
// is on the address EasyRMM's agent left (a move, a fall-back or `set-server`),
// with the check at the agent's address that Move makes. It is called when
// the agent starts, which is after each of them.
func (f *Follower) FollowEasyPatch(ctx context.Context) {
	if f.EasyPatch == nil {
		return
	}
	prev, ok := f.Mover.Store.LoadAddresses().Previous()
	if !ok {
		return
	}
	from, can := f.EasyPatch.Address(ctx)
	left, err := agentproto.MoveTarget(prev.Server)
	if !can || err != nil || from != left {
		return
	}
	if err := f.EasyPatch.Move(ctx, agentproto.MoveFollow, f.Mover.Config.Server); err != nil && !errors.Is(err, ErrSame) {
		f.log().Warn("moving the EasyPatch agent after this agent's own move failed", "error", err)
	}
}
