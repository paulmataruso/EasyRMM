//go:build integration

package app_test

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/config"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// TestCredentialsAPI drives stored credentials through the console API with a
// real keystore on a real socket (ADR-0066, slice 7): the secret is sealed
// when written, absent from every answer but the one that reveals it, and that
// answer needs a second factor, a reason and is never cached.
func TestCredentialsAPI(t *testing.T) {
	sock := escrowKeystore(t)
	h := newHarnessWith(t, false, func(c *config.Config) { c.KeystoreSocket = sock })
	admin, totp := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)

	const secret = "Fw!pass \"word\" <1> & tail\\z"
	var cred struct {
		ID        string `json:"id"`
		Username  string `json:"username"`
		HasSecret bool   `json:"hasSecret"`
		CanReveal bool   `json:"canReveal"`
	}
	r := admin.do("POST", "/api/v1/credentials?subject=site:"+hq.ID, map[string]any{"name": "Edge firewall", "kind": "login", "username": "admin", "secret": secret})
	if r.status != http.StatusCreated || strings.Contains(string(r.body), "pass") || r.header.Get("Cache-Control") != "no-store" {
		t.Fatalf("create: %d %s %v", r.status, r.body, r.header)
	}
	r.decode(t, &cred)
	if !cred.HasSecret || cred.Username != "admin" || !cred.CanReveal {
		t.Fatalf("credential = %+v", cred)
	}

	var list struct {
		Items []struct{ ID string } `json:"items"`
	}
	r = admin.do("GET", "/api/v1/credentials?subject=site:"+hq.ID, nil)
	if r.status != http.StatusOK || strings.Contains(string(r.body), "pass") {
		t.Fatalf("list: %d %s", r.status, r.body)
	}
	r.decode(t, &list)
	if len(list.Items) != 1 {
		t.Fatalf("list = %s", r.body)
	}
	r = admin.do("GET", "/api/v1/credentials/"+cred.ID, nil)
	if r.status != http.StatusOK || strings.Contains(string(r.body), "pass") {
		t.Fatalf("get: %d %s", r.status, r.body)
	}
	// Found by its name, never by its user name.
	var found struct {
		Hits []struct{ Kind string } `json:"hits"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/search?q=firewall", nil, &found)
	if len(found.Hits) != 1 || found.Hits[0].Kind != "credential" {
		t.Fatalf("search by name: %+v", found)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/search?q=admin", nil, &found)
	if len(found.Hits) != 0 {
		t.Fatalf("a user name was searched: %+v", found)
	}

	// Revealing needs a second factor, then a reason; the answer is the secret as text, uncached.
	wantStatus(t, admin.do("POST", "/api/v1/credentials/"+cred.ID+"/secret", map[string]any{"purpose": "reveal", "reason": "ticket 9"}), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, totp, time.Now().Add(30*time.Second))}, nil)
	wantStatus(t, admin.do("POST", "/api/v1/credentials/"+cred.ID+"/secret", map[string]any{"purpose": "reveal"}), http.StatusUnprocessableEntity, "validation_failed")
	var out struct {
		Secret string `json:"secret"`
	}
	r = admin.do("POST", "/api/v1/credentials/"+cred.ID+"/secret", map[string]any{"purpose": "reveal", "reason": "ticket 9"})
	if r.status != http.StatusOK || r.header.Get("Cache-Control") != "no-store" || !strings.HasPrefix(r.header.Get("Content-Type"), "application/json") {
		t.Fatalf("reveal: %d %v %s", r.status, r.header, r.body)
	}
	r.decode(t, &out)
	if out.Secret != secret {
		t.Fatalf("revealed %q", out.Secret)
	}

	// Change the record and replace the secret; the old one is gone.
	admin.expect(http.StatusOK, "PATCH", "/api/v1/credentials/"+cred.ID, map[string]any{"notes": "Rack 2", "secret": "second"}, nil)
	admin.expect(http.StatusOK, "POST", "/api/v1/credentials/"+cred.ID+"/secret", map[string]any{"purpose": "copy", "reason": "after rotation"}, &out)
	if out.Secret != "second" {
		t.Fatalf("after replacing: %q", out.Secret)
	}
	var n int
	if err := h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `SELECT count(*) FROM audit_log WHERE action IN ('credential.reveal', 'credential.copy') AND outcome = 'success'`).Scan(&n)
	}); err != nil || n != 2 {
		t.Errorf("%d read records, want 2 (%v)", n, err)
	}

	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/credentials/"+cred.ID, nil, nil)
	wantStatus(t, admin.do("GET", "/api/v1/credentials/"+cred.ID, nil), http.StatusNotFound, "not_found")
}
