package trust

import (
	"bytes"
	"crypto/sha256"
	"crypto/x509"
	"encoding/hex"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
)

// Removing an authority from the agent's trust once another is served
// (ADR-0057, the end of an authority's replacement).

func certFP(c *x509.Certificate) string {
	sum := sha256.Sum256(c.Raw)
	return hex.EncodeToString(sum[:])
}

// bothAuthorities makes an agent whose CA file holds the private authority and
// a newer one, as after the first phase of replacing the server's authority.
func (f *fixture) bothAuthorities() pki {
	f.t.Helper()
	next := newCA(f.t, "New Authority")
	path, err := f.store.SaveCA(append(pemOf(f.private.ca), pemOf(next.ca)...))
	if err != nil {
		f.t.Fatal(err)
	}
	f.cfg.CAFile = path
	f.cfg.TrustSystem = true
	return next
}

func TestRemovingTheOldAuthorityWhenTheTargetVerifiesWithoutIt(t *testing.T) {
	f := newFixture(t)
	next := f.bothAuthorities()
	p := f.payload("r1", chainOf("t", agentproto.TrustTarget, next.leaf(t, testHost)))
	p.RemoveCerts = []string{certFP(f.private.ca)}
	rep := f.answer(f.sign(p))
	if rep == nil || rep.Refused != "" || !rep.Results[0].OK {
		t.Fatalf("report = %+v", rep)
	}
	got := f.caFileBytes()
	if bytes.Contains(got, pemOf(f.private.ca)) || !bytes.Contains(got, pemOf(next.ca)) {
		t.Errorf("the CA file after the removal:\n%s", got)
	}
	if len(f.client.calls) == 0 {
		t.Error("the running client was not told")
	}
}

func TestRemovalIsRefusedWhenTheTargetNeedsTheOldAuthority(t *testing.T) {
	f := newFixture(t)
	next := f.bothAuthorities()
	before := f.caFileBytes()
	// The chain the server serves is still the old authority's.
	p := f.payload("r1", chainOf("t", agentproto.TrustTarget, f.private.leaf(t, testHost)))
	p.RemoveCerts = []string{certFP(f.private.ca)}
	rep := f.answer(f.sign(p))
	if rep == nil || rep.Results[0].OK {
		t.Fatalf("report = %+v", rep)
	}
	if !bytes.Equal(f.caFileBytes(), before) || !bytes.Contains(before, pemOf(next.ca)) {
		t.Error("the CA file changed")
	}
}

func TestRemovalNeverLeavesTheCAFileEmpty(t *testing.T) {
	f := newFixture(t)
	f.withCAFile()
	before := f.caFileBytes()
	p := f.payload("r1", chainOf("t", agentproto.TrustTarget, f.public.leaf(t, testHost)))
	p.RemoveCerts = []string{certFP(f.private.ca)}
	rep := f.answer(f.sign(p))
	if rep == nil || !strings.Contains(rep.Refused, "empty") {
		t.Fatalf("report = %+v", rep)
	}
	if !bytes.Equal(f.caFileBytes(), before) {
		t.Error("the CA file changed")
	}
}

func TestRemovalNeedsATargetChainAndFingerprints(t *testing.T) {
	f := newFixture(t)
	f.bothAuthorities()
	p := f.payload("r1", chainOf("fb", agentproto.TrustFallback, f.private.leaf(t, testHost)))
	p.RemoveCerts = []string{certFP(f.private.ca)}
	if _, err := agentproto.SignTrust(f.priv, p); err == nil {
		t.Error("a removal without a target chain was signed")
	}
	p = f.payload("r2", chainOf("t", agentproto.TrustTarget, f.private.leaf(t, testHost)))
	p.RemoveCerts = []string{"not a fingerprint"}
	if _, err := agentproto.SignTrust(f.priv, p); err == nil {
		t.Error("a removal of something that is not a fingerprint was signed")
	}
	p.RemoveCerts = make([]string, agentproto.MaxTrustRemoveCerts+1)
	if _, err := agentproto.SignTrust(f.priv, p); err == nil {
		t.Error("too many fingerprints were signed")
	}
}
