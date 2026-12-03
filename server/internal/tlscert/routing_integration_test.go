//go:build integration

package tlscert

import (
	"context"
	"testing"
	"time"

	"github.com/caddyserver/certmagic"
)

// A service whose DNS solver finds no credentials for a name still gets its
// certificate, through HTTP-01 or TLS-ALPN-01 (CertMagic uses DNS-01
// exclusively when an issuer has a solver), and a name added while it runs
// (SetExtraNames) is ordered like the others.
func TestNamesWithoutDNSCredentialsAreOrderedOverHTTPAndAddedNamesToo(t *testing.T) {
	pb := startPebble(t, 3600)
	f := newFixture(t, pb, []string{"rmm.test"}, func(s *Settings) {
		s.DNSSolver = func(context.Context, string) (*certmagic.DNS01Solver, error) { return nil, nil }
	})
	if err := f.svc.Start(f.ctx); err != nil {
		t.Fatal(err)
	}
	f.serve(f.svc)
	f.until(f.svc, "the first name to have a certificate", 90*time.Second, func() bool { return f.row(f.svc, "rmm.test").HasCertificate() })

	if err := f.svc.SetExtraNames(f.ctx, []string{"new.test"}); err != nil {
		t.Fatal(err)
	}
	f.until(f.svc, "the added name to have a certificate", 90*time.Second, func() bool { return f.row(f.svc, "new.test").HasCertificate() })
	if f.served(f.svc, "new.test") == "" {
		t.Fatal("the added name is not served")
	}
	chain, err := f.svc.StoredChain(f.ctx, "new.test")
	if err != nil || len(chain) == 0 {
		t.Fatalf("stored chain of the added name: %v", err)
	}
}
