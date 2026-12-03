//go:build integration

package jobkeys

import (
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"
)

func TestObserveStoresThePatchAgentsAuthorityOnlyWhenValid(t *testing.T) {
	f := newFixture(t)
	dev := f.device("pc")
	obs := func(v string) {
		f.tx(func(tx pgx.Tx) error {
			return f.ring.Observe(f.ctx, tx, Observation{Device: dev, Org: f.org, Site: f.site, PatchAuthority: v, SignedAt: f.now()})
		})
	}
	read := func() string {
		var got *string
		f.tx(func(tx pgx.Tx) error {
			return tx.QueryRow(f.ctx, `SELECT patch_agent_authority FROM devices WHERE id = $1`, dev).Scan(&got)
		})
		if got == nil {
			return "<null>"
		}
		return *got
	}
	if read() != "<null>" {
		t.Fatalf("a new device holds %s", read())
	}
	fp := strings.Repeat("ab", 32)
	obs(fp)
	if read() != fp {
		t.Errorf("a fingerprint: %s", read())
	}
	obs("none")
	if read() != "none" {
		t.Errorf("none: %s", read())
	}
	// Anything else, and a request that carried none, changes nothing.
	for _, v := range []string{"", "NONE", "abc", strings.Repeat("AB", 32), strings.Repeat("zz", 32)} {
		obs(v)
		if read() != "none" {
			t.Errorf("%q was stored: %s", v, read())
		}
	}
}
