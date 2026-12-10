package app

// The Remote Desktop app's gateway on the instance's own web name (ADR-0107): which name that is, whether it is trusted, the
// certificate that signs the files, and the edge case that serves it.

import (
	"context"
	"crypto"
	"crypto/tls"
	"crypto/x509"
	"errors"
	"log/slog"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
)

// gatewayHostPort reads the console origin the name moves recorded ("https://rmm.example.org" or with a port) as the name and
// the port a gateway client dials. A bare name is accepted too.
func gatewayHostPort(origin string) (host, port string) {
	if a, err := netip.ParseAddr(strings.Trim(origin, "[]")); err == nil {
		return a.String(), ""
	}
	if !strings.Contains(origin, "://") {
		origin = "https://" + origin
	}
	u, err := url.Parse(origin)
	if err != nil {
		return "", ""
	}
	return strings.ToLower(strings.TrimSuffix(u.Hostname(), ".")), u.Port()
}

// gatewayHost is the name the gateway answers on: the console's primary name, which follows a move. mstsc is given exactly this
// name, because the edge case must match what the file says.
func gatewayHost(primary func() string) func() string {
	return func() string {
		h, _ := gatewayHostPort(primary())
		return h
	}
}

// nativeGateway names the server for a Remote Desktop app file, or the refusal. The name must be a DNS name, because the client
// checks the gateway's certificate against it (an address gives ip_only), and its certificate must be one that Windows trusts
// without anyone installing anything: the certificates of the names that Let's Encrypt, a proxy or the operator's own
// certificate serve, and not the server's own authority's (a name the console serves only with that certificate gives
// gateway_name_missing, as if there were no name). trusted says whether a name has such a certificate.
func nativeGateway(primary func() string, trusted func(host string) bool) func(context.Context) (string, string) {
	return func(context.Context) (string, string) {
		host, port := gatewayHostPort(primary())
		if host == "" {
			return "", "gateway_name_missing"
		}
		if _, err := netip.ParseAddr(host); err == nil {
			return "", "ip_only"
		}
		if !trusted(host) {
			return "", "gateway_name_missing"
		}
		if port != "" && port != "443" {
			host = net.JoinHostPort(host, port)
		}
		return host, ""
	}
}

// trustedName says whether a name's certificate is one a computer trusts with no help: always when TLS ends at a proxy, or the
// certificate is the operator's own or from Let's Encrypt; for the internal authority's mode only the name pair that was added
// with a Let's Encrypt certificate.
func (d *Deps) trustedName(cfg *config.Config) func(string) bool {
	return func(host string) bool {
		if cfg.TLSMode != config.TLSInternal {
			return true
		}
		return d.TLSAdd != nil && d.TLSAdd.Trusted(host)
	}
}

// setServing is the edge telling the app which function serves a name's certificate, so that the files are signed with the
// certificate the client sees on the gateway's name. It is not called when TLS ends at a proxy: the server holds no key then.
func (d *Deps) setServing(get getCertificate) { d.serving.Store(&get) }

// fileSigner is the certificate chain and key of the gateway's name as the edge serves them now (ADR-0107, D-G16: the same
// certificate the client trusts for the connection; its renewals follow with no step here). Without one (TLS ends at a proxy, or
// the edge is not up) the file is unsigned.
func (d *Deps) fileSigner(gateway string) ([]*x509.Certificate, crypto.Signer, error) {
	p := d.serving.Load()
	if p == nil {
		return nil, nil, errors.New("this server holds no certificate for the gateway's name")
	}
	host, _, err := net.SplitHostPort(gateway)
	if err != nil {
		host = gateway
	}
	c, err := (*p)(&tls.ClientHelloInfo{ServerName: host, SupportedVersions: []uint16{tls.VersionTLS13, tls.VersionTLS12}})
	if err != nil || c == nil || len(c.Certificate) == 0 {
		return nil, nil, errors.New("no certificate for the gateway's name")
	}
	key, ok := c.PrivateKey.(crypto.Signer)
	if !ok {
		return nil, nil, errors.New("the certificate's key cannot sign")
	}
	var chain []*x509.Certificate
	for _, der := range c.Certificate {
		cert, err := x509.ParseCertificate(der)
		if err != nil {
			return nil, nil, err
		}
		chain = append(chain, cert)
	}
	return chain, key, nil
}

// remoteDesktopGateway builds the gateway, its edge case in front of next, and wires the relay's file builder and name to it.
func (d *Deps) remoteDesktopGateway(cfg *config.Config, primary func() string, next http.Handler, log *slog.Logger) http.Handler {
	d.HyperVRelay.WithNative(relay.NativeConfig{Modules: d.Modules, Gateway: nativeGateway(primary, d.trustedName(cfg)), Files: relay.NewFileBuilder(d.fileSigner)})
	gw := d.HyperVRelay.NewGateway(relay.GatewayOptions{
		ClientAddr: func(r *http.Request) netip.Addr { return httpapi.ClientIP(r) },
		Saturated:  func() { d.gatewaySaturated(log) },
		Logger:     log,
	})
	return gw.Edge(gatewayHost(primary), next)
}

// gatewaySaturated is a server health notice: the gateway's pre-authentication cap was reached three times in ten minutes, so
// something is opening connections to it faster than people do.
func (d *Deps) gatewaySaturated(log *slog.Logger) {
	log.Warn("remote desktop gateway: the pre-authentication connection cap was reached repeatedly")
	if d.Notify == nil {
		return
	}
	ctx := context.Background()
	if err := d.Notify.RaisePlatformNotice(ctx, "rdgw_saturated", "gateway", "The Remote Desktop gateway is being flooded",
		"Connections to the Remote Desktop app's gateway reached the server's limit several times in ten minutes. People who are not signed in can open them, so look at the audit log for rdgw.lockout and rdgw.unknown_token rows to see where they come from."); err != nil {
		log.Warn("remote desktop gateway: the saturation notice could not be raised", "error", err)
	}
}
