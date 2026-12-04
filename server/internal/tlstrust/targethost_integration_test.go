//go:build integration

package tlstrust_test

import (
	"net/netip"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/tlstrust"
)

// A move's question about a name other than the one the agent is at goes to an
// agent that announced it, as the target host, even when the agent sits on an IP
// address (ADR-0061). An agent that did not announce it is not sent one.
func TestATargetNameIsAskedOfAnAgentOnAnIPAddress(t *testing.T) {
	f := newFixture(t)
	const ip = "192.0.2.10"
	target := chain(t, agentproto.TrustTarget, origin)
	ca := caChain(t)
	if err := f.svc.Ask(f.ctx, []uuid.UUID{f.dev.ID}, tlstrust.Target{Origin: origin, Chains: []tlstrust.Chain{target}, AddCerts: [][]byte{ca}}, false); err != nil {
		t.Fatal(err)
	}
	beat := func(caps ...string) *agentproto.TrustPayload {
		s := f.svc.Heartbeat(f.ctx, f.dev, tlstrust.Beat{Origin: ip, IP: netip.MustParseAddr(ip), Caps: caps, AgentSHA256: "aaa"})
		if s == nil {
			return nil
		}
		p, err := agentproto.VerifyTrust(f.pub, *s, f.dev.ID.String(), ip, time.Now())
		if err != nil {
			t.Fatalf("the instruction does not verify: %v", err)
		}
		return &p
	}

	if p := beat(agentproto.CapTrust); p != nil {
		t.Fatalf("an agent that did not announce target hosts was sent %+v", p)
	}
	p := beat(agentproto.CapTrust, agentproto.CapTrustHost)
	if p == nil || p.TargetHost != origin || len(p.TargetChains) != 1 || len(p.Chains) != 0 || len(p.AddCerts) != 1 {
		t.Fatalf("instruction = %+v", p)
	}

	// The answer is recorded against the row, as for any chain.
	rep := &agentproto.TrustReport{ID: p.ID, Trusts: "system+ca-file", Widened: true,
		Results: []agentproto.TrustResult{{Chain: p.TargetChains[0].ID, Scope: agentproto.TrustScopeAgent, OK: true}}}
	f.svc.Heartbeat(f.ctx, f.dev, tlstrust.Beat{Origin: ip, IP: netip.MustParseAddr(ip), Caps: []string{agentproto.CapTrust, agentproto.CapTrustHost}, AgentSHA256: "aaa", Report: rep})
	if n := f.count(`SELECT count(*) FROM device_tls_trust WHERE state = 'passed' AND purpose = 'target' AND host = $1`, origin); n != 1 {
		t.Errorf("%d target rows passed", n)
	}
}
