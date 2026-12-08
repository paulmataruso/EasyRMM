package rdgw

import (
	"context"
	"crypto/tls"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/coder/websocket"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

func TestSameHost(t *testing.T) {
	for _, c := range []struct {
		host, name string
		want       bool
	}{
		{"rmm.example.org", "rmm.example.org", true},
		{"RMM.Example.ORG", "rmm.example.org", true},
		{"rmm.example.org:443", "rmm.example.org", true},
		{"rmm.example.org:8443", "rmm.example.org:443", true},
		{"rmm.example.org.", "rmm.example.org", true},
		{"[2001:db8::1]:443", "2001:db8::1", true},
		{"other.example.org", "rmm.example.org", false},
		{"rmm.example.org.evil.test", "rmm.example.org", false},
		{"", "rmm.example.org", false},
	} {
		if got := sameHost(c.host, c.name); got != c.want {
			t.Errorf("sameHost(%q, %q) = %v", c.host, c.name, got)
		}
	}
}

// consoleMarker answers what the console would: a page that proves the request went past the edge case.
var consoleMarker = http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
	w.WriteHeader(http.StatusTeapot)
	_, _ = io.WriteString(w, "console "+r.URL.Path)
})

func TestEdgeRoutesByNameAndPath(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	g := New(fastCfg(b))
	name := "rmm.example.org"
	h := g.Edge(func() string { return name }, consoleMarker)
	do := func(host, method, path string, hdr map[string]string) *httptest.ResponseRecorder {
		r := httptest.NewRequest(method, path, nil)
		r.Host = host
		for k, v := range hdr {
			r.Header.Set(k, v)
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, r)
		return w
	}
	for _, c := range []struct {
		what, host, method, path string
		code                     int
		body                     string
	}{
		{"the gateway path without an upgrade, unarmed or not", name, "GET", hvaccess.GatewayPath, 404, ""},
		{"/KdcProxy on the gateway's name", name, "POST", hvaccess.KDCProxyPath, 404, ""},
		{"/KdcProxy with a port in the Host header", name + ":443", "POST", hvaccess.KDCProxyPath, 404, ""},
		{"RPC over HTTP", name, "RPC_IN_DATA", hvaccess.RPCPathPrefix + "rpcproxy.dll", 404, ""},
		{"the console's own path", name, "GET", "/api/v1/health", http.StatusTeapot, "console /api/v1/health"},
		{"the gateway path on another name is the console's", "mesh.example.org", "GET", hvaccess.GatewayPath, http.StatusTeapot, "console " + hvaccess.GatewayPath},
		{"/KdcProxy on another name is the console's", "mesh.example.org", "POST", hvaccess.KDCProxyPath, http.StatusTeapot, "console " + hvaccess.KDCProxyPath},
		{"a lookalike path", name, "GET", hvaccess.GatewayPath + "x", http.StatusTeapot, "console " + hvaccess.GatewayPath + "x"},
	} {
		w := do(c.host, c.method, c.path, nil)
		if w.Code != c.code || w.Body.String() != c.body {
			t.Errorf("%s: %d %q", c.what, w.Code, w.Body)
		}
	}
	// With no name the edge case does nothing.
	name = ""
	if w := do("rmm.example.org", "POST", hvaccess.KDCProxyPath, nil); w.Code != http.StatusTeapot {
		t.Errorf("no gateway name: %d", w.Code)
	}
	// A move of the console's name moves the gateway with it.
	name = "new.example.org"
	if w := do("new.example.org", "POST", hvaccess.KDCProxyPath, nil); w.Code != 404 || w.Body.Len() != 0 {
		t.Errorf("the new name: %d", w.Code)
	}
	if w := do("rmm.example.org", "POST", hvaccess.KDCProxyPath, nil); w.Code != http.StatusTeapot {
		t.Errorf("the old name: %d", w.Code)
	}
	if g.Stats().NotFound < 5 {
		t.Errorf("the 404s are counted: %+v", g.Stats())
	}
}

// One name, one TLS configuration with h2 and http/1.1 (Gate H): mstsc's gateway connection offers no ALPN and gets HTTP/1.1,
// which is what the tunnel needs; its Kerberos side connection offers h2 to /KdcProxy and gets a quick 404 over h2.
func TestEdgeOneNameServesTheTunnelAndTheKdcProxyProbe(t *testing.T) {
	s := newFakeSession()
	b, _ := okBroker(s)
	b.armed = func(AddrKey) bool { return false }
	g := New(fastCfg(b))
	srv := httptest.NewUnstartedServer(g.Edge(func() string { return "example.com" }, consoleMarker))
	srv.EnableHTTP2 = true
	srv.StartTLS()
	t.Cleanup(srv.Close)

	// The side connection: ALPN h2, POST /KdcProxy, as mstsc sends it.
	h2 := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true, NextProtos: []string{"h2", "http/1.1"}}, ForceAttemptHTTP2: true}, Timeout: 5 * time.Second} //nolint:gosec // a test server's own certificate
	req, _ := http.NewRequest(http.MethodPost, srv.URL+hvaccess.KDCProxyPath, strings.NewReader(strings.Repeat("k", 247)))
	req.Host = "example.com"
	req.Header.Set("User-Agent", "kerberos/1.0")
	resp, err := h2.Do(req)
	if err != nil {
		t.Fatal(err)
	}
	body, _ := io.ReadAll(resp.Body)
	_ = resp.Body.Close()
	if resp.ProtoMajor != 2 || resp.StatusCode != 404 || len(body) != 0 {
		t.Errorf("the KdcProxy probe: HTTP/%d %d %q", resp.ProtoMajor, resp.StatusCode, body)
	}

	// The gateway connection offers no ALPN: HTTP/1.1, and an upgrade that is refused only because no token is outstanding.
	noALPN := &http.Client{Transport: &http.Transport{TLSClientConfig: &tls.Config{InsecureSkipVerify: true}, ForceAttemptHTTP2: false, TLSNextProto: map[string]func(string, *tls.Conn) http.RoundTripper{}}} //nolint:gosec // as above
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	_, rsp, err := websocket.Dial(ctx, srv.URL+hvaccess.GatewayPath, &websocket.DialOptions{HTTPClient: noALPN, HTTPHeader: http.Header{"Host": {"example.com"}}, Host: "example.com"}) //nolint:bodyclose // an upgrade response has no body to close
	if err == nil {
		t.Fatal("no token is outstanding: the upgrade must be refused")
	}
	if rsp == nil || rsp.StatusCode != 404 || rsp.ProtoMajor != 1 {
		t.Errorf("the upgrade answer: %+v", rsp)
	}
}
