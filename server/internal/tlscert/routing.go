package tlscert

import (
	"context"
	"crypto/x509"

	"github.com/caddyserver/certmagic"
)

// routingIssuer orders through DNS-01 when DNS credentials cover the name's
// zone and through the embedded issuer (HTTP-01 and TLS-ALPN-01) otherwise.
// Both issuers are for the same CA and account, so the embedded one answers
// for everything else CertMagic asks an issuer (its key, renewal information,
// revocation, the pre-check).
type routingIssuer struct {
	*certmagic.ACMEIssuer
	dns *certmagic.ACMEIssuer
	has func(ctx context.Context, name string) bool
}

// Issue obtains the certificate for the CSR's names.
func (r *routingIssuer) Issue(ctx context.Context, csr *x509.CertificateRequest) (*certmagic.IssuedCertificate, error) {
	if len(csr.DNSNames) > 0 && r.has(ctx, csr.DNSNames[0]) {
		return r.dns.Issue(ctx, csr)
	}
	return r.ACMEIssuer.Issue(ctx, csr)
}
