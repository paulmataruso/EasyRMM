package agentproto

import (
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"testing"
	"time"
)

func TestMoveInstructionRefusals(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	other, _, _ := ed25519.GenerateKey(rand.Reader)
	now := time.Date(2026, 11, 28, 10, 0, 0, 0, time.UTC)
	p := MovePayload{V: 1, ID: "m1", DeviceID: "dev-1", Agent: MoveAgentEasyRMM,
		From: "https://old.example.net", To: "https://rmm.example.com", Nonce: "n1", IssuedAt: now}
	s, err := SignMove(priv, p)
	if err != nil {
		t.Fatal(err)
	}
	if got, err := VerifyMove(Keys{pub}, s, "dev-1", "n1", "https://old.example.net/", now.Add(-time.Hour)); err != nil || got.To != p.To {
		t.Fatalf("a good move: %v %v", got, err)
	}
	for name, c := range map[string]struct {
		key                   Keys
		device, nonce, server string
		last                  time.Time
		want                  error
	}{
		"another device":  {Keys{pub}, "dev-2", "n1", "https://old.example.net", time.Time{}, ErrMoveDevice},
		"another nonce":   {Keys{pub}, "dev-1", "n2", "https://old.example.net", time.Time{}, ErrMoveNonce},
		"not at from":     {Keys{pub}, "dev-1", "n1", "https://else.example.net", time.Time{}, ErrMoveFrom},
		"already applied": {Keys{pub}, "dev-1", "n1", "https://old.example.net", now, ErrMoveOld},
		"untrusted key":   {Keys{other}, "dev-1", "n1", "https://old.example.net", time.Time{}, ErrMoveSignature},
		"no keys":         {nil, "dev-1", "n1", "https://old.example.net", time.Time{}, ErrMoveSignature},
	} {
		if _, err := VerifyMove(c.key, s, c.device, c.nonce, c.server, c.last); !errors.Is(err, c.want) {
			t.Errorf("%s: %v, want %v", name, err, c.want)
		}
	}
	for name, mut := range map[string]func(*MovePayload){
		"plain http target": func(p *MovePayload) { p.To = "http://rmm.example.com" },
		"a path":            func(p *MovePayload) { p.To = "https://rmm.example.com/x" },
		"not canonical":     func(p *MovePayload) { p.To = "https://RMM.example.com" },
		"another agent":     func(p *MovePayload) { p.Agent = "meshagent" },
		"no nonce":          func(p *MovePayload) { p.Nonce = "" },
		"version":           func(p *MovePayload) { p.V = 2 },
	} {
		q := p
		mut(&q)
		if _, err := SignMove(priv, q); !errors.Is(err, ErrMoveMalformed) {
			t.Errorf("%s: signed: %v", name, err)
		}
	}
}

func TestMoveInstructionForTheEasyPatchAgent(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	now := time.Date(2026, 12, 3, 10, 0, 0, 0, time.UTC)
	p := MovePayload{V: 1, ID: "m1", DeviceID: "dev-1", Agent: MoveAgentEasyPatch,
		From: "https://old.example.net", To: "https://rmm.example.com", Nonce: "n1", IssuedAt: now}
	s, err := SignMove(priv, p)
	if err != nil {
		t.Fatal(err)
	}
	if got, err := VerifyMoveFor(MoveAgentEasyPatch, Keys{pub}, s, "dev-1", "n1", "https://old.example.net/", time.Time{}); err != nil || got.Agent != MoveAgentEasyPatch {
		t.Fatalf("a good move: %v %v", got, err)
	}
	// An instruction for one agent never moves the other.
	if _, err := VerifyMove(Keys{pub}, s, "dev-1", "n1", "https://old.example.net", time.Time{}); !errors.Is(err, ErrMoveAgent) {
		t.Errorf("EasyRMM's agent took the EasyPatch agent's move: %v", err)
	}
	r, _ := SignMove(priv, MovePayload{V: 1, ID: "m1", DeviceID: "dev-1", Agent: MoveAgentEasyRMM,
		From: "https://old.example.net", To: "https://rmm.example.com", Nonce: "n1", IssuedAt: now})
	if _, err := VerifyMoveFor(MoveAgentEasyPatch, Keys{pub}, r, "dev-1", "n1", "https://old.example.net", time.Time{}); !errors.Is(err, ErrMoveAgent) {
		t.Errorf("the EasyPatch agent took EasyRMM's move: %v", err)
	}
	// From is the EasyPatch agent's own address.
	if _, err := VerifyMoveFor(MoveAgentEasyPatch, Keys{pub}, s, "dev-1", "n1", "https://else.example.net", time.Time{}); !errors.Is(err, ErrMoveFrom) {
		t.Errorf("from: %v", err)
	}
	if _, err := VerifyMoveFor(MoveAgentEasyPatch, Keys{pub}, s, "dev-1", "n2", "https://old.example.net", time.Time{}); !errors.Is(err, ErrMoveNonce) {
		t.Errorf("nonce: %v", err)
	}
}
