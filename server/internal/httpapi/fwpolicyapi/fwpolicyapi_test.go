package fwpolicyapi

import (
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
)

func TestAddress(t *testing.T) {
	r := httptest.NewRequest(http.MethodGet, "/api/v1/me/address", nil)
	r.RemoteAddr = "203.0.113.7:51000"
	w := httptest.NewRecorder()
	if err := (&API{}).address(w, r); err != nil {
		t.Fatal(err)
	}
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"address":"203.0.113.7"`) {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
}

func TestRoutesNeedSignIn(t *testing.T) {
	mux := http.NewServeMux()
	New(nil, nil).Register(mux)
	for _, route := range []struct{ method, path string }{
		{"GET", "/api/v1/devices/00000000-0000-0000-0000-000000000001/firewall/policy"},
		{"POST", "/api/v1/devices/00000000-0000-0000-0000-000000000001/firewall/policy/preview"},
		{"GET", "/api/v1/devices/00000000-0000-0000-0000-000000000001/firewall/policy/ports"},
		{"POST", "/api/v1/devices/00000000-0000-0000-0000-000000000001/firewall/policy/apply"},
		{"POST", "/api/v1/devices/00000000-0000-0000-0000-000000000001/firewall/policy/undo"},
		{"GET", "/api/v1/me/address"},
	} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(route.method, route.path, strings.NewReader("{}")))
		if w.Code != http.StatusUnauthorized && w.Code != http.StatusForbidden {
			t.Errorf("%s %s answered %d without a session", route.method, route.path, w.Code)
		}
	}
}
