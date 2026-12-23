//go:build integration

package app_test

import (
	"net/http"
	"strings"
	"testing"
	"time"
)

// TestTRMMImportThroughTheServer: the import's routes are served by the
// server, for super administrators, with a step-up at Connect, and the
// address policy the server runs with refuses a loopback address before any
// connection. No TacticalRMM is reached: every address here is refused first.
func TestTRMMImportThroughTheServer(t *testing.T) {
	h := newHarness(t, false)
	admin, secret := setUp(t, h)
	const key = "FAKEKEY0123456789ABCDEFGHIJKLMNO" //nolint:gosec // a test key
	withKey := func(r *http.Request) { r.Header.Set("X-TRMM-Key", key) }

	var list struct {
		Items []any `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/trmm-imports", nil, &list)
	if list.Items == nil || len(list.Items) != 0 {
		t.Fatalf("imports %+v", list)
	}
	acme := orgID(t, admin, "Acme")
	invite(t, h, admin, "otto@acme.example", []map[string]any{{"role": "org_admin", "organizationId": acme}})
	other := h.client()
	other.signIn("otto@acme.example", "a long and unusual passphrase", "")
	wantStatus(t, other.do("GET", "/api/v1/trmm-imports", nil), http.StatusForbidden, "")

	wantStatus(t, admin.do("POST", "/api/v1/trmm-imports/connect", map[string]string{"address": "https://10.1.2.3"}, withKey), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)
	r := admin.do("POST", "/api/v1/trmm-imports/connect", map[string]string{"address": "http://10.1.2.3"}, withKey)
	wantStatus(t, r, http.StatusUnprocessableEntity, "validation_failed")
	r = admin.do("POST", "/api/v1/trmm-imports/connect", map[string]string{"address": "https://127.0.0.1:9"}, withKey)
	wantStatus(t, r, http.StatusUnprocessableEntity, "validation_failed")
	if !strings.Contains(string(r.body), "does not connect to 127.0.0.1") {
		t.Errorf("a loopback address: %s", r.body)
	}
	wantStatus(t, admin.do("POST", "/api/v1/trmm-imports/connect", map[string]string{"address": "https://169.254.169.254"}, withKey), http.StatusUnprocessableEntity, "validation_failed")
	if strings.Contains(h.logs.String(), key) {
		t.Error("the key was logged")
	}
}
