package easypatch

import (
	"crypto/x509"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestProbeRootFindsTheRootTheChainVerifiesTo(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	defer srv.Close()
	pool := x509.NewCertPool()
	pool.AddCert(srv.Certificate())
	root, err := probeRoot(t.Context(), srv.URL, pool)
	if err != nil || Fingerprint(root.Raw) != Fingerprint(srv.Certificate().Raw) {
		t.Fatalf("root %v, %v", root, err)
	}
	// Not an authority the pool holds: the connection is refused.
	if _, err := probeRoot(t.Context(), srv.URL, x509.NewCertPool()); err == nil {
		t.Error("verified against an empty pool")
	}
	if _, err := probeRoot(t.Context(), "https://", pool); err == nil {
		t.Error("probed an address with no host")
	}
	srv.Close()
	if _, err := probeRoot(t.Context(), srv.URL, pool); err == nil {
		t.Error("probed a closed port")
	}
}
