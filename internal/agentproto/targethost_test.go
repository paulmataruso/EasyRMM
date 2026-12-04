package agentproto

import (
	"crypto/ed25519"
	"crypto/rand"
	"errors"
	"testing"
	"time"
)

func TestTargetHostRoundTripFromAnIPAddress(t *testing.T) {
	pub, priv, _ := ed25519.GenerateKey(rand.Reader)
	now := time.Now()
	p := goodTrust(t, now)
	p.Origin = "192.0.2.10"
	p.Chains = nil
	p.TargetHost = "rmm.example.com"
	p.TargetChains = []TrustChain{{ID: "t1", Purpose: TrustTarget, Chain: []string{testCert(t)}}}
	s, err := SignTrust(priv, p)
	if err != nil {
		t.Fatal(err)
	}
	got, err := VerifyTrust(pub, s, "dev-1", "192.0.2.10", now)
	if err != nil || got.TargetHost != "rmm.example.com" || len(got.TargetChains) != 1 {
		t.Fatalf("got %+v, %v", got, err)
	}
}

func TestTargetHostRefusals(t *testing.T) {
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	now := time.Now()
	chain := []TrustChain{{ID: "t1", Purpose: TrustTarget, Chain: []string{testCert(t)}}}
	for name, mod := range map[string]func(*TrustPayload){
		"an IP origin with no target host":  func(p *TrustPayload) { p.Origin = "192.0.2.10" },
		"a target host that is the origin":  func(p *TrustPayload) { p.TargetHost, p.TargetChains = p.Origin, chain },
		"a target host that is an IP":       func(p *TrustPayload) { p.TargetHost, p.TargetChains = "192.0.2.11", chain },
		"target chains with no target host": func(p *TrustPayload) { p.TargetChains = chain },
		"an origin in upper case": func(p *TrustPayload) {
			p.Origin, p.TargetHost, p.TargetChains = "RMM.example.com", "b.example.com", chain
		},
		"too many chains with the target's": func(p *TrustPayload) {
			p.TargetHost = "b.example.com"
			for i := 0; i < MaxTrustChains; i++ {
				p.TargetChains = append(p.TargetChains, TrustChain{ID: string(rune('a' + i)), Purpose: TrustTarget, Chain: chain[0].Chain})
			}
		},
	} {
		p := goodTrust(t, now)
		mod(&p)
		if _, err := SignTrust(priv, p); !errors.Is(err, ErrTrustMalformed) {
			t.Errorf("%s: %v", name, err)
		}
	}
}
