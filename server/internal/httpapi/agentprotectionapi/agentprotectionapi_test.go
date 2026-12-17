package agentprotectionapi_test

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi/agentprotectionapi"
)

// The routes register without a conflict, and each asks for a signed-in
// session before anything else (the permission and the step-up follow).
func TestRoutesRegisterAndNeedASession(t *testing.T) {
	mux := http.NewServeMux()
	agentprotectionapi.New(nil, nil).Register(mux)
	const base = "/api/v1/organizations/6f1e1c0e-2f55-4f0e-8b7e-0d9f3f5e8a11/agent-protection"
	for _, c := range []struct{ method, path string }{
		{"GET", base},
		{"PUT", base},
		{"PUT", base + "/password"},
		{"POST", base + "/password/reveal"},
	} {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(c.method, c.path, nil))
		if rec.Code != http.StatusUnauthorized {
			t.Errorf("%s %s: %d, want 401 without a session", c.method, c.path, rec.Code)
		}
	}
}
