//go:build integration

package app_test

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// Saved accounts of an organization, site or group over HTTP: saving and deleting need a fresh second factor, nothing returns a
// password, and what a computer would use is read from the resolve route.
func TestHTTPSavedAccounts(t *testing.T) {
	h := newHarnessWith(t, false, withRemote(t))
	admin, secret := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var site struct {
		ID string `json:"id"`
	}
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ"}, &site)
	var win string
	if err := h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), `INSERT INTO devices (organization_id, site_id, name, hostname, platform, mesh_node_id, remote_online)
			VALUES ($1, $2, 'WIN-SRV', 'WIN-SRV', 'windows', 'node//acct1', true) RETURNING id`, acme, site.ID).Scan(&win)
	}); err != nil {
		t.Fatal(err)
	}
	body := map[string]any{"level": "organization", "targetId": acme, "purpose": "guest", "label": "Default admin", "domain": "CORP", "username": "svc-admin", "password": rdpPassword}

	wantStatus(t, admin.do("PUT", "/api/v1/saved-accounts", body), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)

	r := admin.expect(http.StatusOK, "PUT", "/api/v1/saved-accounts", body, nil)
	if strings.Contains(strings.ToLower(string(r.body)), "password") || strings.Contains(string(r.body), "sealed") || r.header.Get("Cache-Control") != "no-store" {
		t.Errorf("the save answered with more than it should: %s", r.body)
	}
	var list struct {
		Accounts []map[string]any `json:"accounts"`
		CanSave  bool             `json:"canSave"`
	}
	g := admin.expect(http.StatusOK, "GET", "/api/v1/saved-accounts?level=organization&targetId="+acme, nil, &list)
	if len(list.Accounts) != 1 || list.Accounts[0]["username"] != "svc-admin" || !list.CanSave || strings.Contains(strings.ToLower(string(g.body)), "password") {
		t.Fatalf("list: %s", g.body)
	}
	id, _ := list.Accounts[0]["id"].(string)

	var res struct {
		Candidates []map[string]any `json:"candidates"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/devices/"+win+"/saved-accounts/resolve?purpose=guest", nil, &res)
	if len(res.Candidates) != 1 || res.Candidates[0]["level"] != "organization" || res.Candidates[0]["id"] != id || res.Candidates[0]["levelName"] != "Acme" {
		t.Errorf("resolve: %+v", res)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/devices/"+win+"/saved-accounts/resolve?purpose=host", nil, &res)
	if len(res.Candidates) != 0 {
		t.Errorf("a guest account resolved for a host: %+v", res)
	}
	wantStatus(t, admin.do("GET", "/api/v1/devices/"+win+"/saved-accounts/resolve?purpose=nope", nil), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("GET", "/api/v1/devices/"+uuid.NewString()+"/saved-accounts/resolve?purpose=guest", nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("GET", "/api/v1/saved-accounts?level=site&targetId=nope", nil), http.StatusUnprocessableEntity, "validation_failed")
	wantStatus(t, admin.do("GET", "/api/v1/saved-accounts?level=site&targetId="+uuid.NewString(), nil), http.StatusNotFound, "not_found")
	body["password"] = 5
	if r := admin.do("PUT", "/api/v1/saved-accounts", body); r.status != http.StatusUnprocessableEntity {
		t.Errorf("a password that is not text: %d %s", r.status, r.body)
	}

	// A second account, edited without its password, then made the default (ADR-0126).
	body["password"], body["label"] = rdpPassword, "Backup admin"
	var second struct {
		ID        string `json:"id"`
		IsDefault bool   `json:"isDefault"`
		Domain    string `json:"domain"`
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/saved-accounts", body, &second)
	if second.IsDefault {
		t.Error("a second account took the default")
	}
	admin.expect(http.StatusOK, "PUT", "/api/v1/saved-accounts/"+second.ID, map[string]any{"label": "Backup", "domain": "NEW", "username": "svc-backup"}, &second)
	if second.Domain != "NEW" {
		t.Errorf("edit: %+v", second)
	}
	r = admin.expect(http.StatusOK, "PUT", "/api/v1/saved-accounts/"+second.ID+"/default", map[string]any{}, &second)
	if !second.IsDefault || r.header.Get("Cache-Control") != "no-store" || strings.Contains(strings.ToLower(string(r.body)), "password") {
		t.Errorf("set default: %s", r.body)
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/devices/"+win+"/saved-accounts/resolve?purpose=guest", nil, &res)
	if len(res.Candidates) != 2 || res.Candidates[0]["id"] != second.ID || res.Candidates[0]["isDefault"] != true {
		t.Errorf("resolve with two: %+v", res)
	}
	wantStatus(t, admin.do("PUT", "/api/v1/saved-accounts/"+uuid.NewString(), map[string]any{"username": "x"}), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("PUT", "/api/v1/saved-accounts/"+uuid.NewString()+"/default", map[string]any{}), http.StatusNotFound, "not_found")

	wantStatus(t, admin.do("DELETE", "/api/v1/saved-accounts/"+id, nil), http.StatusNoContent, "")
	wantStatus(t, admin.do("DELETE", "/api/v1/saved-accounts/"+id, nil), http.StatusNotFound, "not_found")
	if strings.Contains(h.logs.String(), "wörd") {
		t.Error("the password reached the server's logs")
	}
}
