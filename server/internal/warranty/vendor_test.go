package warranty

import (
	"context"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"
)

// makers stands in for both services.
func makers(t *testing.T) *httptest.Server {
	t.Helper()
	mux := http.NewServeMux()
	mux.HandleFunc("POST /token", func(w http.ResponseWriter, r *http.Request) {
		if r.PostFormValue("grant_type") != "client_credentials" || r.PostFormValue("client_secret") != "s3cret" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		_, _ = w.Write([]byte(`{"access_token":"tok"}`))
	})
	mux.HandleFunc("GET /dell", func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("Authorization") != "Bearer tok" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		_, _ = w.Write([]byte(`[{"serviceTag":"TAG1","shipDate":"2024-01-05T06:00:00Z","entitlements":[
			{"startDate":"2024-01-05T00:00:00Z","endDate":"2025-01-05T23:59:59Z","serviceLevelDescription":"Basic"},
			{"startDate":"2025-01-06T00:00:00Z","endDate":"2029-01-05T23:59:59Z","serviceLevelDescription":"ProSupport"}]},
			{"serviceTag":"TAG2","invalid":true,"entitlements":[]}]`))
	})
	mux.HandleFunc("GET /lenovo", func(w http.ResponseWriter, r *http.Request) {
		switch {
		case r.Header.Get("ClientID") != "lnv":
			w.WriteHeader(http.StatusUnauthorized)
		case r.URL.Query().Get("Serial") == "SLOW":
			w.WriteHeader(http.StatusTooManyRequests)
		case r.URL.Query().Get("Serial") == "NOPE":
			_, _ = w.Write([]byte(`{"ErrorCode":100}`))
		default:
			_, _ = w.Write([]byte(`{"Serial":"PF1","Shipped":"2023-03-01T00:00:00Z","Warranty":[{"Start":"2023-03-01T00:00:00Z","End":"2027-02-28T00:00:00Z","Name":"Premier"}]}`))
		}
	})
	srv := httptest.NewServer(mux)
	t.Cleanup(srv.Close)
	return srv
}

// pointAt sends a service's lookups to the stand-in.
func pointAt(s *Service, url string) {
	s.dellTokenURL, s.dellURL, s.lenovoURL = url+"/token", url+"/dell", url+"/lenovo"
	s.host = func(string) bool { return true }
	s.client = func() (*http.Client, error) { return http.DefaultClient, nil }
}

func TestVendors(t *testing.T) {
	s := &Service{now: time.Now}
	pointAt(s, makers(t).URL)
	ctx := context.Background()

	if _, err := s.dellToken(ctx, credentials{clientID: "id", secret: "wrong"}); !errors.Is(err, errAuth) {
		t.Fatalf("a wrong secret: %v", err)
	}
	token, err := s.dellToken(ctx, credentials{clientID: "id", secret: "s3cret"})
	if err != nil {
		t.Fatal(err)
	}
	m, err := s.dell(ctx, token, []string{"TAG1", "TAG2"})
	if err != nil {
		t.Fatal(err)
	}
	e := m["TAG1"]
	if !e.Found || e.End.Format(time.DateOnly) != "2029-01-05" || e.Start.Format(time.DateOnly) != "2024-01-05" || e.ServiceLevel != "ProSupport" {
		t.Errorf("TAG1: %+v", e)
	}
	if m["TAG2"].Found || m["TAG3"].Found {
		t.Errorf("unknown tags: %+v", m)
	}

	l, err := s.lenovo(ctx, credentials{secret: "lnv"}, "PF1")
	if err != nil || !l.Found || l.End.Format(time.DateOnly) != "2027-02-28" || l.Shipped.IsZero() {
		t.Errorf("lenovo: %+v %v", l, err)
	}
	if l, err = s.lenovo(ctx, credentials{secret: "lnv"}, "NOPE"); err != nil || l.Found {
		t.Errorf("an unknown serial: %+v %v", l, err)
	}
	if _, err = s.lenovo(ctx, credentials{secret: "lnv"}, "SLOW"); !errors.Is(err, errBusy) {
		t.Errorf("the rate limit: %v", err)
	}

	// Only the fixed hosts are reached.
	s.host = nil
	if _, err := s.lenovo(ctx, credentials{secret: "lnv"}, "PF1"); err == nil {
		t.Error("another host was reached")
	}
}

func TestVendorOf(t *testing.T) {
	for k, want := range map[string]string{"dell": VendorDell, "lenovo": VendorLenovo, "hp": VendorHP, "supermicro": "", "": ""} {
		if got := vendorOf(k); got != want {
			t.Errorf("%q: %q, want %q", k, got, want)
		}
	}
}
