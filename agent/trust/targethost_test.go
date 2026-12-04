package trust

import (
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// A move's target name other than the one the agent connects to: its chains are
// verified for that name and, when they pass, the agent's trust widens
// (ADR-0061).
func TestATargetHostIsVerifiedForItsOwnNameAndWidensTrust(t *testing.T) {
	f := newFixture(t)
	f.withCAFile()
	p := f.payload("h1")
	p.TargetHost = "new.example.com"
	p.TargetChains = []agentproto.TrustChain{chainOf("t", agentproto.TrustTarget, f.public.leaf(t, "new.example.com"))}
	rep := f.answer(f.sign(p))
	if rep == nil || rep.Refused != "" || len(rep.Results) != 1 || !rep.Results[0].OK || !rep.Widened || rep.Trusts != "system+ca-file" {
		t.Fatalf("report = %+v", rep)
	}
}

func TestATargetHostChainForAnotherNameDoesNotWiden(t *testing.T) {
	f := newFixture(t)
	f.withCAFile()
	before := f.caFileBytes()
	p := f.payload("h2")
	p.TargetHost = "new.example.com"
	// A chain made for the agent's own name is not one for the target.
	p.TargetChains = []agentproto.TrustChain{chainOf("t", agentproto.TrustTarget, f.public.leaf(t, testHost))}
	rep := f.answer(f.sign(p))
	if rep == nil || rep.Refused != "" || len(rep.Results) != 1 || rep.Results[0].OK || rep.Widened {
		t.Fatalf("report = %+v", rep)
	}
	f.unchanged(before, false)
}

func TestAnAgentAnnouncesTargetHostChecks(t *testing.T) {
	f := newFixture(t)
	var got bool
	for _, c := range f.agent.Caps() {
		got = got || c == agentproto.CapTrustHost
	}
	if !got {
		t.Errorf("caps = %v", f.agent.Caps())
	}
}
