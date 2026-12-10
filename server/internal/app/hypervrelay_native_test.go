package app

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/tls"
	"crypto/x509"
	"crypto/x509/pkix"
	"errors"
	"math/big"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/config"
)

// The Remote Desktop app's files name the server by its primary console name, as a name and a port the client can dial. An
// address, no name, or a name with only the server's own authority behind it is a refusal with its code.
func TestNativeGateway(t *testing.T) {
	yes := func(string) bool { return true }
	for _, c := range []struct {
		primary, name, refusal string
		trusted                func(string) bool
	}{
		{"https://rmm.example.org", "rmm.example.org", "", yes},
		{"rmm.example.org", "rmm.example.org", "", yes},
		{"https://RMM.Example.org.", "rmm.example.org", "", yes},
		{"https://rmm.example.org:443", "rmm.example.org", "", yes},
		{"https://rmm.example.org:8443", "rmm.example.org:8443", "", yes},
		{"", "", "gateway_name_missing", yes},
		{"https://203.0.113.7", "", "ip_only", yes},
		{"https://203.0.113.7:8443", "", "ip_only", yes},
		{"https://[2001:db8::1]", "", "ip_only", yes},
		{"[2001:db8::1]", "", "ip_only", yes},
		{"2001:db8::1", "", "ip_only", yes},
		{"https://rmm.internal.lan", "", "gateway_name_missing", func(string) bool { return false }},
		{"https://rmm.example.org", "rmm.example.org", "", func(h string) bool { return h == "rmm.example.org" }},
	} {
		name, refusal := nativeGateway(func() string { return c.primary }, c.trusted)(context.Background())
		if name != c.name || refusal != c.refusal {
			t.Errorf("%q: got %q, %q; want %q, %q", c.primary, name, refusal, c.name, c.refusal)
		}
	}
}

func TestGatewayHostFollowsTheName(t *testing.T) {
	name := "https://old.example.org"
	h := gatewayHost(func() string { return name })
	if h() != "old.example.org" {
		t.Fatal(h())
	}
	name = "https://new.example.org:8443"
	if h() != "new.example.org" {
		t.Fatal(h())
	}
}

func TestTrustedNameByMode(t *testing.T) {
	d := &Deps{}
	for mode, want := range map[config.TLSMode]bool{config.TLSOffload: true, config.TLSAcme: true, config.TLSManual: true, config.TLSInternal: false} {
		if got := d.trustedName(&config.Config{TLSMode: mode})("rmm.example.org"); got != want {
			t.Errorf("%v: %v", mode, got)
		}
	}
}

// The signing certificate is the one the edge serves for the gateway's name at that moment.
func TestFileSignerReadsTheEdgesCertificate(t *testing.T) {
	d := &Deps{}
	if _, _, err := d.fileSigner("rmm.example.org"); err == nil {
		t.Error("no edge yet: no signer")
	}
	k, _ := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	tpl := &x509.Certificate{SerialNumber: big.NewInt(5), Subject: pkix.Name{CommonName: "rmm.example.org"}, NotBefore: time.Now().Add(-time.Hour), NotAfter: time.Now().Add(time.Hour)}
	der, err := x509.CreateCertificate(rand.Reader, tpl, tpl, k.Public(), k)
	if err != nil {
		t.Fatal(err)
	}
	var asked []string
	d.setServing(func(h *tls.ClientHelloInfo) (*tls.Certificate, error) {
		asked = append(asked, h.ServerName)
		if h.ServerName == "none.example.org" {
			return nil, errors.New("no")
		}
		return &tls.Certificate{Certificate: [][]byte{der}, PrivateKey: k}, nil
	})
	chain, key, err := d.fileSigner("rmm.example.org:8443")
	if err != nil || len(chain) != 1 || key == nil || asked[0] != "rmm.example.org" {
		t.Fatalf("%v %v %v", err, chain, asked)
	}
	if _, _, err := d.fileSigner("none.example.org"); err == nil {
		t.Error("a name with no certificate gives no signer")
	}
	d.setServing(func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
		return &tls.Certificate{Certificate: [][]byte{der}, PrivateKey: "not a key"}, nil
	})
	if _, _, err := d.fileSigner("rmm.example.org"); err == nil {
		t.Error("a key that cannot sign")
	}
	d.setServing(func(*tls.ClientHelloInfo) (*tls.Certificate, error) {
		return &tls.Certificate{Certificate: [][]byte{{1, 2, 3}}, PrivateKey: k}, nil
	})
	if _, _, err := d.fileSigner("rmm.example.org"); err == nil {
		t.Error("an unreadable certificate")
	}
}

// A saturated gateway with no notification service is only a log line; nothing panics.
func TestGatewaySaturatedWithoutNotices(t *testing.T) {
	(&Deps{}).gatewaySaturated(discard())
}
