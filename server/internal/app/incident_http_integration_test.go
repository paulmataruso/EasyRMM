//go:build integration

package app_test

import (
	"net/http"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// The incident routes (ADR-0057, "Amended 2026-12-03"): super administrators
// only, every change behind the step-up, and a component that is off says so.
func TestHTTPIncidentRoutesNeedStepUpAndSayWhenAComponentIsOff(t *testing.T) {
	h := newHarness(t, false)
	admin := h.client()
	setup, _ := os.ReadFile(filepath.Join(h.dataDir, "setup-token"))
	const pw = "correct horse battery staple"
	admin.expect(http.StatusNoContent, "POST", "/api/v1/setup", map[string]string{"token": strings.TrimSpace(string(setup)),
		"email": "admin@msp.example", "displayName": "Ada", "password": pw}, nil)
	secret := admin.signIn("admin@msp.example", pw, "")
	const base = "/api/v1/settings/incident"

	if r := h.client().do("GET", base+"/remote-keys", nil); r.status != http.StatusUnauthorized {
		t.Fatalf("signed out: %d %s", r.status, r.body)
	}
	for _, p := range []string{"/remote-keys/replace", "/remote-keys/rollback", "/remote-keys/finish", "/remote-keys/apply",
		"/authority/begin", "/authority/switch", "/authority/rollback", "/authority/finish", "/authority/resend"} {
		if r := admin.do("POST", base+p, map[string]string{}); r.status != http.StatusUnauthorized || r.errorCode(t) != "step_up_required" {
			t.Fatalf("%s without step-up: %d %s", p, r.status, r.body)
		}
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)
	// The harness runs without remote access: there is nothing to replace.
	if r := admin.do("GET", base+"/remote-keys", nil); r.status != http.StatusNotFound {
		t.Fatalf("remote access off: %d %s", r.status, r.body)
	}
	if r := admin.do("POST", base+"/remote-keys/replace", map[string]string{}); r.status != http.StatusNotFound {
		t.Fatalf("replace with remote access off: %d %s", r.status, r.body)
	}
	// The harness serves a certificate of its own, not the server's authority.
	if r := admin.do("GET", base+"/authority", nil); r.status != http.StatusNotFound {
		t.Fatalf("authority off: %d %s", r.status, r.body)
	}
	if r := admin.do("POST", base+"/authority/begin", map[string]string{}); r.status != http.StatusNotFound {
		t.Fatalf("begin with the authority off: %d %s", r.status, r.body)
	}
}
