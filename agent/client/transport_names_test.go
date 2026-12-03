package client

import (
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/pem"
	"math/big"
	"os"
	"path/filepath"
	"testing"
	"time"
)

// With a CA file, an IP address is reached through that file alone and a DNS
// name through the system's roots as well (ADR-0055, 5b1): that is what lets
// an agent enrolled on an address follow a move to a name with a public
// certificate.
func TestTransportTrustsTheSystemForANameOnly(t *testing.T) {
	key, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatal(err)
	}
	tmpl := &x509.Certificate{SerialNumber: big.NewInt(1), Subject: pkix.Name{CommonName: "test ca"}, NotBefore: time.Now().Add(-time.Hour),
		NotAfter: time.Now().Add(time.Hour), IsCA: true, BasicConstraintsValid: true, KeyUsage: x509.KeyUsageCertSign}
	der, err := x509.CreateCertificate(rand.Reader, tmpl, tmpl, &key.PublicKey, key)
	if err != nil {
		t.Fatal(err)
	}
	file := filepath.Join(t.TempDir(), "ca.pem")
	if err := os.WriteFile(file, pem.EncodeToMemory(&pem.Block{Type: "CERTIFICATE", Bytes: der}), 0o600); err != nil {
		t.Fatal(err)
	}
	for _, c := range []struct {
		host   string
		system bool
	}{{"203.0.113.10", false}, {"2001:db8::10", false}, {"[2001:db8::10]", false}, {"rmm.example.com", true}} {
		tr, err := transport(file, false, c.host)
		if err != nil {
			t.Fatal(err)
		}
		both := tr.TLSClientConfig.VerifyConnection != nil
		if both != c.system || (!both && tr.TLSClientConfig.RootCAs == nil) {
			t.Errorf("%s: system roots %v, want %v", c.host, both, c.system)
		}
	}
}
