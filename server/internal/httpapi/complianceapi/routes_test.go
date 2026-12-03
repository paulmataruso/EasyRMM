package complianceapi_test

import (
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/httpapi/complianceapi"
)

// The routes register without a conflict (the mux panics on one), and each of those added for the packs,
// the score, the OSCAL catalog and retention asks for a signed-in session before anything else.
func TestRoutesRegisterAndNeedASession(t *testing.T) {
	mux := http.NewServeMux()
	complianceapi.New(nil, nil, nil).Register(mux)
	const org = "/api/v1/organizations/6f1e1c0e-2f55-4f0e-8b7e-0d9f3f5e8a11/compliance/"
	for _, c := range []struct{ method, path string }{
		{"GET", org + "frameworks/nist-800-171r2/oscal-catalog"},
		{"GET", org + "frameworks/nist-800-171r2/oscal-profile"},
		{"POST", org + "assessments/6f1e1c0e-2f55-4f0e-8b7e-0d9f3f5e8a12/requirements/AC.L2-3.1.1/copy-whole-determination"},
		{"GET", org + "frameworks/nist-800-171r2"},
		{"GET", org + "retention"},
		{"POST", org + "retention/purge"},
		{"GET", "/api/v1/devices/6f1e1c0e-2f55-4f0e-8b7e-0d9f3f5e8a11/compliance/summary"},
		{"GET", "/api/v1/sites/6f1e1c0e-2f55-4f0e-8b7e-0d9f3f5e8a11/compliance/summary"},
	} {
		rec := httptest.NewRecorder()
		mux.ServeHTTP(rec, httptest.NewRequest(c.method, c.path, nil))
		if rec.Code != http.StatusUnauthorized {
			t.Errorf("%s %s: %d, want 401 without a session", c.method, c.path, rec.Code)
		}
	}
}
