//go:build integration

package app_test

import (
	"context"
	"encoding/json"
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

// TestCredentialKeyRotationExportAndImportAPI drives the key rotation and the
// encrypted export and import through the console API: each needs a step-up,
// the file holds no secret, a wrong passphrase finds nothing, and a restore
// gives the same secrets back.
func TestCredentialKeyRotationExportAndImportAPI(t *testing.T) {
	sock := escrowKeystore(t)
	h := newHarnessWith(t, false, func(c *config.Config) { c.KeystoreSocket = sock })
	admin, totp := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	base := "/api/v1/organizations/" + acme + "/credentials/"
	const pass = "correct horse battery"

	wantStatus(t, admin.do("POST", base+"export", map[string]string{"passphrase": pass}), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, totp, time.Now().Add(30*time.Second))}, nil)
	wantStatus(t, admin.do("POST", base+"export", map[string]string{"passphrase": pass}), http.StatusConflict, "no_credentials")
	wantStatus(t, admin.do("POST", base+"rotate-key", nil), http.StatusConflict, "no_credential_key")

	const secret = "api-secret-\"value\"-9931"
	var cred struct {
		ID string `json:"id"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/credentials?subject=organization:"+acme, map[string]any{"name": "Core switch", "kind": "login", "username": "root", "secret": secret}, &cred)

	wantStatus(t, admin.do("POST", base+"export", map[string]string{"passphrase": "short"}), http.StatusUnprocessableEntity, "validation_failed")
	r := admin.do("POST", base+"export", map[string]string{"passphrase": pass})
	if r.status != http.StatusOK || r.header.Get("Cache-Control") != "no-store" || r.header.Get("X-Content-Type-Options") != "nosniff" ||
		!strings.HasPrefix(r.header.Get("Content-Disposition"), "attachment;") || r.header.Get("Content-Type") != "application/octet-stream" {
		t.Fatalf("export: %d %v", r.status, r.header)
	}
	file := append([]byte{}, r.body...)
	for _, leak := range []string{secret, "Core switch", "root", "correct horse"} {
		if strings.Contains(string(file), leak) {
			t.Fatalf("the file holds %q", leak)
		}
	}

	// Rotate the key; the secret still reveals.
	admin.expect(http.StatusAccepted, "POST", base+"rotate-key", nil, nil)
	var out struct {
		Secret string `json:"secret"`
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/credentials/"+cred.ID+"/secret", map[string]any{"purpose": "reveal", "reason": "after rotation"}, &out)
	if out.Secret != secret {
		t.Fatalf("after rotation: %q", out.Secret)
	}

	imp := func(p string, check bool, body []byte) response {
		return admin.do("POST", base+"import", map[string]any{"passphrase": p, "checkOnly": check, "file": json.RawMessage(body)})
	}
	wantStatus(t, imp("another long passphrase", true, file), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, imp(pass, true, []byte(`{"format":"x"}`)), http.StatusUnprocessableEntity, "validation_failed")
	var res struct {
		Valid, CheckOnly bool
		Existing         int
		Created          int
	}
	admin.expect(http.StatusOK, "POST", base+"import", map[string]any{"passphrase": pass, "checkOnly": true, "file": json.RawMessage(file)}, &res)
	if !res.Valid || !res.CheckOnly || res.Existing != 1 || res.Created != 0 {
		t.Fatalf("check: %+v", res)
	}
	admin.expect(http.StatusNoContent, "DELETE", "/api/v1/credentials/"+cred.ID, nil, nil)
	admin.expect(http.StatusOK, "POST", base+"import", map[string]any{"passphrase": pass, "file": json.RawMessage(file)}, &res)
	if res.Created != 1 || res.CheckOnly {
		t.Fatalf("import: %+v", res)
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/credentials/"+cred.ID+"/secret", map[string]any{"purpose": "reveal", "reason": "after restore"}, &out)
	if out.Secret != secret {
		t.Fatalf("after restore: %q", out.Secret)
	}
	wantStatus(t, admin.do("POST", base+"import", map[string]any{"passphrase": "x"}), http.StatusUnprocessableEntity, "validation_failed")
	big := admin.do("POST", base+"import", map[string]any{"passphrase": pass, "pad": strings.Repeat("a", 25<<20)})
	if big.status != http.StatusRequestEntityTooLarge {
		t.Fatalf("an oversized import: %d", big.status)
	}
}
