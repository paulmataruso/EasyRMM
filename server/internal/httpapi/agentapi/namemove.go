package agentapi

import (
	"context"
	"slices"
	"time"

	"net/http"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
)

// Moves says where an agent that reached the server on an origin should be
// (namemoves.Service, ADR-0061).
type Moves interface {
	TargetFor(ctx context.Context, origin string) (to string, issuedAt time.Time, ok bool, err error)
}

// WithMoves has heartbeats carry the signed move instruction of an agent that
// announced it, when the deployment moved to a new name and the agent is not
// on it.
func (a *API) WithMoves(m Moves) *API {
	a.moves = m
	return a
}

// moveInstruction is the instruction for the agent behind r, nil for none. The
// origin is the address the request arrived on, in the form the agent keeps
// its server in, so that the instruction's From is the agent's own. EasyRMM's
// agent is moved first; once it is on the new name, or when it cannot move,
// the EasyPatch agent on the device is offered its own move, whatever address
// EasyRMM's agent uses (ADR-0061, slice 2).
func (a *API) moveInstruction(r *http.Request, d *agents.Device, caps []string) *agentproto.SignedMove {
	if d.Retired {
		return nil
	}
	from, err := agentproto.MoveTarget("https://" + r.Host)
	if err != nil {
		return nil
	}
	if slices.Contains(caps, agentproto.CapMoveEasyRMM) {
		if sm := a.signMove(r, d, agentproto.MoveAgentEasyRMM, from); sm != nil {
			return sm
		}
	}
	if !slices.Contains(caps, agentproto.CapMoveEasyPatch) || a.inv == nil {
		return nil
	}
	ep, err := a.inv.EasyPatch(r.Context(), d.ID)
	if err != nil {
		a.log.Warn("agent: reading the EasyPatch agent's address failed", "error", err, "device_id", d.ID)
		return nil
	}
	if ep == nil || ep.Status != "Active" || !slices.Contains(ep.Capabilities, agentproto.EasyPatchCapSetServer) {
		return nil
	}
	epFrom, err := agentproto.MoveTarget(ep.ServerURL)
	if err != nil {
		return nil
	}
	return a.signMove(r, d, agentproto.MoveAgentEasyPatch, epFrom)
}

// signMove signs the move of agent from the address it is at, nil when the
// deployment has nothing for it.
func (a *API) signMove(r *http.Request, d *agents.Device, agent, from string) *agentproto.SignedMove {
	to, at, ok, err := a.moves.TargetFor(r.Context(), from)
	if err != nil {
		a.log.Warn("agent: reading the name moves failed", "error", err, "device_id", d.ID)
		return nil
	}
	if !ok {
		return nil
	}
	c, _ := r.Context().Value(signedCallKey{}).(signedCall)
	sm, err := a.svc.MoveInstruction(r.Context(), d.ID, agent, c.req.Nonce(), from, to, at)
	if err != nil {
		a.log.Warn("agent: signing a move instruction failed", "error", err, "device_id", d.ID, "agent", agent)
		return nil
	}
	return sm
}
