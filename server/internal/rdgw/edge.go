package rdgw

import (
	"net"
	"net/http"
	"strings"
)

// Edge is the server's case for the gateway (ADR-0107, plan 6.1). It sits in front of everything that decides by the console's
// name, so that nothing redirects, routes or sessions a request mstsc makes: mstsc cannot follow a 308, and it carries no cookie.
//
// On the gateway's name only:
//   - the gateway path goes to the gateway, which answers 404 with no body to anything it does not accept, and while no token is
//     outstanding;
//   - /KdcProxy and the RPC over HTTP paths get the same bodyless 404 at once. mstsc opens a second TLS 1.3 connection to the
//     gateway's name for /KdcProxy when the target logon can use Kerberos (a domain style user name; spike run M-2), with ALPN h2.
//     It ignores a 404 and the session opens with NTLM, so the answer is quick and final, and never a hang or a console page;
//   - everything else is next's, which is the console.
//
// Any other name, including MeshCentral's, is next's untouched. The gateway name is the instance's own console name: the gateway
// connection offers no ALPN (spike run M-2), so the one TLS configuration, with h2 and http/1.1, serves both; the tunnel is HTTP/1.1
// (ServeHTTP refuses anything else) and the h2 side connection reaches this handler as an ordinary request.
//
// name is read on every request, because a move of the console name changes it. It returns "" when there is none.
func (g *Gateway) Edge(name func() string, next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if want := name(); want != "" && sameHost(r.Host, want) {
			switch {
			case IsGatewayPath(r.URL.Path):
				g.ServeHTTP(w, r)
				return
			case IsRefusedPath(r.URL.Path):
				g.stats.notFound.Add(1)
				notFound(w)
				return
			}
		}
		next.ServeHTTP(w, r)
	})
}

// sameHost compares a request's Host header with a gateway name (a bare name, or one with a port), by name only: the port is the
// listener's, and the name is what the certificate and the file carry.
func sameHost(hostHeader, name string) bool {
	return strings.EqualFold(hostOnly(hostHeader), hostOnly(name))
}

func hostOnly(h string) string {
	if host, _, err := net.SplitHostPort(h); err == nil {
		h = host
	}
	return strings.Trim(strings.TrimSuffix(h, "."), "[]")
}
