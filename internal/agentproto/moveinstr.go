package agentproto

import (
	"crypto/ed25519"
	"encoding/base64"
	"encoding/json"
	"errors"
	"time"
)

// The signed move instruction (ADR-0061, slice 4). The server tells an agent
// on an old address, in a heartbeat answer, to move to a new one. The
// instruction is signed with the job key under a context of its own and bound
// to the heartbeat request's nonce, as a download is, so that a recorded
// answer is useless in any other exchange. The agent still makes the address
// check before it switches: this only says where to look.

// CapMoveEasyRMM is announced in HeartbeatRequest.Caps by an agent that
// parses a move instruction for itself; the server sends one only to such an
// agent (ADR-0009).
const CapMoveEasyRMM = "move.easyrmm"

// MovePayloadVersion is the version of MovePayload.
const MovePayloadVersion = 1

// MoveAgentEasyRMM is MovePayload.Agent for EasyRMM's own agent.
const MoveAgentEasyRMM = "easyrmm"

// MovePayload tells one device's agent to move to another address.
type MovePayload struct {
	V int `json:"v"`
	// ID names the move.
	ID       string `json:"id"`
	DeviceID string `json:"deviceId"`
	Agent    string `json:"agent"`
	// From is the address the agent is at; To the address it moves to, both
	// https origins in the form MoveTarget gives.
	From  string `json:"from"`
	To    string `json:"to"`
	Nonce string `json:"nonce"`
	// IssuedAt orders moves: the agent applies one only when it is later than
	// the last it applied.
	IssuedAt time.Time `json:"issuedAt"`
}

// SignedMove is a MovePayload with the server's signature.
type SignedMove struct {
	// Payload is the MovePayload JSON, base64 (standard, padded).
	Payload string `json:"payload"`
	// Signature is the Ed25519 signature, base64 (standard, padded).
	Signature string `json:"signature"`
}

const moveSigContext = "EASYRMM-MOVE-SIG-V1\n"

// Errors from VerifyMove.
var (
	ErrMoveSignature = errors.New("agentproto: the move's signature does not verify with the server key this agent trusts")
	ErrMoveMalformed = errors.New("agentproto: the move is malformed")
	ErrMoveDevice    = errors.New("agentproto: the move is for another device")
	ErrMoveNonce     = errors.New("agentproto: the move is for another request")
	ErrMoveFrom      = errors.New("agentproto: the move is from an address this agent is not at")
	ErrMoveOld       = errors.New("agentproto: the move is not later than the last one this agent applied")
)

func (p MovePayload) validate() error {
	if p.V != MovePayloadVersion || p.ID == "" || len(p.ID) > 64 || p.DeviceID == "" || len(p.DeviceID) > 64 ||
		p.Agent != MoveAgentEasyRMM || p.Nonce == "" || len(p.Nonce) > 128 || p.IssuedAt.IsZero() {
		return ErrMoveMalformed
	}
	for _, a := range []string{p.From, p.To} {
		if got, err := MoveTarget(a); err != nil || got != a {
			return ErrMoveMalformed
		}
	}
	return nil
}

// SignMove signs a move with the server's job key. It refuses a payload the
// agent would refuse as malformed.
func SignMove(key ed25519.PrivateKey, p MovePayload) (SignedMove, error) {
	if err := p.validate(); err != nil {
		return SignedMove{}, err
	}
	b, err := json.Marshal(p)
	if err != nil {
		return SignedMove{}, err
	}
	sig := ed25519.Sign(key, append([]byte(moveSigContext), b...))
	return SignedMove{Payload: base64.StdEncoding.EncodeToString(b), Signature: base64.StdEncoding.EncodeToString(sig)}, nil
}

// VerifyMove checks a signed move with the keys the agent trusts and returns
// its payload. It refuses one for another device; for another nonce than the
// heartbeat request the agent sent; with unknown fields; whose From is not
// the agent's current server; whose To is not an https origin; whose IssuedAt
// is not later than last (the last move the agent applied, zero for none);
// and one that does not verify.
func VerifyMove[K KeyArg](key K, s SignedMove, deviceID, nonce, server string, last time.Time) (MovePayload, error) {
	b, err := base64.StdEncoding.DecodeString(s.Payload)
	if err != nil {
		return MovePayload{}, ErrMoveMalformed
	}
	sig, err := base64.StdEncoding.DecodeString(s.Signature)
	if err != nil || !keysOf(key).verify(append([]byte(moveSigContext), b...), sig) {
		return MovePayload{}, ErrMoveSignature
	}
	var p MovePayload
	if err := decodeStrict(b, &p); err != nil {
		return MovePayload{}, ErrMoveMalformed
	}
	if err := p.validate(); err != nil {
		return p, err
	}
	cur, err := MoveTarget(server)
	switch {
	case p.DeviceID != deviceID:
		return p, ErrMoveDevice
	case p.Nonce != nonce:
		return p, ErrMoveNonce
	case err != nil || p.From != cur:
		return p, ErrMoveFrom
	case !p.IssuedAt.After(last):
		return p, ErrMoveOld
	}
	return p, nil
}
