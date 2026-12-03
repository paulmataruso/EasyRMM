package tlsaddname

import (
	"context"
	"net"
	"net/http"
	"net/http/httptest"
	"testing"
)

func TestHostPort(t *testing.T) {
	for _, c := range []struct{ name, port, want string }{
		{"rmm.example.com", "", "rmm.example.com"},
		{"rmm.example.com", "443", "rmm.example.com"},
		{"rmm.example.com", "8443", "rmm.example.com:8443"},
	} {
		if got := hostPort(c.name, c.port); got != c.want {
			t.Errorf("hostPort(%q, %q) = %q; want %q", c.name, c.port, got, c.want)
		}
	}
}

// The self-check asks the configured HTTPS port, not 443.
func TestDefaultFetchUsesTheConfiguredPort(t *testing.T) {
	srv := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != ReachPath {
			http.NotFound(w, r)
			return
		}
		_, _ = w.Write([]byte("token-1\n"))
	}))
	defer srv.Close()
	_, port, _ := net.SplitHostPort(srv.Listener.Addr().String())

	s := New(Deps{Port: port})
	got, err := s.deps.Fetch(context.Background(), "localhost")
	if err != nil || got != "token-1" {
		t.Fatalf("fetch on the configured port: %q %v", got, err)
	}
	// Without the port the fetch goes to 443, where nothing answers here.
	if _, err := New(Deps{}).deps.Fetch(context.Background(), "localhost"); err == nil {
		t.Fatal("a fetch without a port reached the test server")
	}
}
