//go:build integration

package tlstrust_test

import (
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/tlstrust"
)

func TestARemovalAsksForTheTargetAndTheFingerprintsToDrop(t *testing.T) {
	f := newFixture(t)
	target := chain(t, agentproto.TrustTarget, origin)
	drop := strings.Repeat("cd", 32)
	ask := func(force bool, remove ...string) {
		t.Helper()
		if err := f.svc.Ask(f.ctx, []uuid.UUID{f.dev.ID}, tlstrust.Target{Origin: origin, Chains: []tlstrust.Chain{target}, RemoveCerts: remove}, force); err != nil {
			t.Fatal(err)
		}
	}
	ask(false, drop)
	p := f.beat(f.dev, nil)
	if p == nil || len(p.Chains) != 1 || len(p.RemoveCerts) != 1 || p.RemoveCerts[0] != drop || len(p.AddCerts) != 0 {
		t.Fatalf("instruction = %+v", p)
	}
	rep := report(p, true, "")
	f.beat(f.dev, func(b *tlstrust.Beat) { b.Report = rep })
	if n := f.count(`SELECT count(*) FROM device_tls_trust WHERE state = 'pending'`); n != 0 {
		t.Fatalf("%d pending after the report", n)
	}
	// The same question keeps its answer; a different fingerprint is a new question.
	ask(false, drop)
	if n := f.count(`SELECT count(*) FROM device_tls_trust WHERE state = 'pending'`); n != 0 {
		t.Errorf("%d pending after the same question", n)
	}
	ask(false, strings.Repeat("ef", 32))
	if n := f.count(`SELECT count(*) FROM device_tls_trust WHERE state = 'pending'`); n != 1 {
		t.Errorf("%d pending after another fingerprint", n)
	}
}
