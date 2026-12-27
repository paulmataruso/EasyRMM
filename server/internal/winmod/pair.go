package winmod

import (
	"context"
	"encoding/json"
	"errors"
	"slices"

	"github.com/google/uuid"
)

// Pair parameters: every half of a pair names the other host and the other half's operation ID (ADR-0115 section 1.2).
const (
	ParamPairOpID     = "pairOpId"
	ParamPeerDeviceID = "peerDeviceId"
)

// checkPair is the catalog's rule for a pair's half: it starts an operation, says its role and the other half's kind,
// takes the other half's opId and the other host as required GUIDs, and binds only parameters it declares.
func (a Action) checkPair() error {
	if a.Pair == nil {
		return nil
	}
	if a.Operation == "" || a.Control != "" {
		return errors.New("a pair's half starts an operation")
	}
	if a.Pair.Role != PairReceive && a.Pair.Role != PairSend {
		return errors.New("a pair's half is a receive or a send")
	}
	if !operationKind.MatchString(a.Pair.Partner) || a.Pair.Partner == a.Operation {
		return errors.New("a pair's half names the other half's operation kind")
	}
	has := func(name string, t Type, required bool) bool {
		return slices.ContainsFunc(a.Params, func(p Param) bool { return p.Name == name && (t == "" || p.Type == t) && (!required || p.Required) })
	}
	if !has(ParamPairOpID, GUID, true) || !has(ParamPeerDeviceID, GUID, true) {
		return errors.New("a pair's half declares required pairOpId and peerDeviceId parameters of type guid")
	}
	for _, b := range a.Pair.Bind {
		if !has(b, "", false) {
			return errors.New("a pair binds only parameters it declares")
		}
	}
	return nil
}

// OwnReceive is the operation a pair's send does not count against itself: its own receive, named by pairOpId, which
// is open on the other host with this one as its peer (ADR-0115 section 1.2, "One open operation"). uuid.Nil for a
// receive, an action that is not a pair's half, or a pairOpId that is not a GUID.
func OwnReceive(a Action, params json.RawMessage) uuid.UUID {
	if a.Pair == nil || a.Pair.Role != PairSend {
		return uuid.Nil
	}
	var p struct {
		PairOpID string `json:"pairOpId"`
	}
	if json.Unmarshal(params, &p) != nil {
		return uuid.Nil
	}
	id, err := uuid.Parse(p.PairOpID)
	if err != nil {
		return uuid.Nil
	}
	return id
}

type ownReceiveKey struct{}

// WithOwnReceive marks ctx as the start of a pair's send whose own receive is op: the device-change gate's Hyper-V
// blocker, which runs for the send on both hosts, leaves that one record out. uuid.Nil leaves ctx as it is.
func WithOwnReceive(ctx context.Context, op uuid.UUID) context.Context {
	if op == uuid.Nil {
		return ctx
	}
	return context.WithValue(ctx, ownReceiveKey{}, op)
}

// OwnReceiveOf is the record WithOwnReceive named, or uuid.Nil.
func OwnReceiveOf(ctx context.Context) uuid.UUID {
	op, _ := ctx.Value(ownReceiveKey{}).(uuid.UUID)
	return op
}
