package httpapi

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

// An origin that changes while the server runs joins the framing policy and
// the session's origin check at the moment of a request.
func TestExtraOriginsAreReadPerRequest(t *testing.T) {
	var extra []string
	h := SecurityHeaders(true, "https://mesh.a", func() []string { return extra })(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
	csp := func() string {
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/", nil))
		return rec.Header().Get("Content-Security-Policy")
	}
	if c := csp(); !strings.Contains(c, "frame-src https://mesh.a;") {
		t.Errorf("before: %q", c)
	}
	extra = []string{"https://mesh.b"}
	if c := csp(); !strings.Contains(c, "frame-src https://mesh.a https://mesh.b;") {
		t.Errorf("after: %q", c)
	}

	s, err := NewSessions(nil, []byte("0123456789abcdef0123456789abcdef"), []string{"https://a"}, true)
	if err != nil {
		t.Fatal(err)
	}
	var consoles []string
	s.WithExtraOrigins(func() []string { return consoles })
	post := func(origin string) bool {
		r := httptest.NewRequest(http.MethodPost, "/", nil)
		r.Header.Set("Origin", origin)
		return s.sameOrigin(r)
	}
	if !post("https://a") || post("https://b") {
		t.Error("configured origin only")
	}
	consoles = []string{"https://b"}
	if !post("https://b") || post("https://c") {
		t.Error("the added origin is accepted, others are not")
	}
}
