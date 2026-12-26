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

// TestADAccountAPI drives the Active Directory account through the console API
// with a real keystore (ADR-0125): set and remove need a second factor, no
// answer holds the password, the generic credential routes leave it alone, and
// the test is a job on a controller that is given the account by the server.
func TestADAccountAPI(t *testing.T) {
	sock := escrowKeystore(t)
	h := newHarnessWith(t, false, func(c *config.Config) { c.KeystoreSocket = sock })
	admin, totp := setUp(t, h)
	acme := orgID(t, admin, "Acme")
	var hq idObj
	admin.expect(http.StatusCreated, "POST", "/api/v1/organizations/"+acme+"/sites", map[string]string{"name": "HQ", "timezone": "UTC"}, &hq)
	org, site := "/api/v1/ad-account?subject=organization:"+acme, "/api/v1/ad-account?subject=site:"+hq.ID
	const password = "Domain-Marker-77!"
	body := map[string]string{"username": `CORP\svc`, "secret": password}

	exec := func(sql string, args ...any) string {
		t.Helper()
		var out string
		if err := h.db.DB.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
			return tx.QueryRow(context.Background(), sql, args...).Scan(&out)
		}); err != nil {
			t.Fatal(err)
		}
		return out
	}

	wantStatus(t, admin.do("PUT", org, body), http.StatusUnauthorized, "step_up_required")
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, totp, time.Now().Add(30*time.Second))}, nil)
	r := admin.do("PUT", org, body)
	if r.status != http.StatusOK || r.header.Get("Cache-Control") != "no-store" || strings.Contains(string(r.body), "Marker") {
		t.Fatalf("set: %d %s", r.status, r.body)
	}
	wantStatus(t, admin.do("PUT", org, map[string]string{"username": "svc", "secret": "x"}), http.StatusUnprocessableEntity, "validation_failed")
	r = admin.do("GET", site, nil)
	if r.status != http.StatusOK || !strings.Contains(string(r.body), `"inherited":{`) || strings.Contains(string(r.body), "Marker") {
		t.Fatalf("site card: %d %s", r.status, r.body)
	}

	dc := exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at, agent_accepts, roles)
		VALUES ($1, $2, 'DC1', 'DC1', 'windows', decode(repeat('ab', 32), 'hex'), now(), now(), '{job.pwsh,job.params}', '[{"name":"ad_ds"}]') RETURNING id::text`, acme, hq.ID)
	use := admin.do("GET", "/api/v1/devices/"+dc+"/ad-account", nil)
	if use.status != http.StatusOK || !strings.Contains(string(use.body), `"applies":true`) || !strings.Contains(string(use.body), `"level":"organization"`) {
		t.Fatalf("device: %d %s", use.status, use.body)
	}
	wantStatus(t, admin.do("GET", "/api/v1/devices/00000000-0000-0000-0000-000000000001/ad-account", nil), http.StatusNotFound, "not_found")

	// The test: refused until a controller has been read, then a job given the account by the server.
	test := "/api/v1/ad-account/test?subject=organization:" + acme
	wantStatus(t, admin.do("POST", test, map[string]any{}), http.StatusConflict, "no_controller")
	exec(`INSERT INTO windows_module_snapshots (device_id, module, action, taken_at, data)
		VALUES ($1, 'active_directory', 'active_directory.status', now(), '{"domain":"corp.test","domainSid":"S-1-5-21-1-2-3","controller":"dc1.corp.test"}') RETURNING 'ok'`, dc)
	r = admin.do("POST", test, map[string]any{})
	if r.status != http.StatusAccepted || !strings.Contains(string(r.body), `"controller"`) {
		t.Fatalf("test: %d %s", r.status, r.body)
	}
	if got := exec(`SELECT string_agg(s.name, ',' ORDER BY s.name) FROM winmod_job_secrets s JOIN jobs j ON j.id = s.job_id`); got != "credPassword,credUser" {
		t.Errorf("sealed for the job: %s", got)
	}

	// The list shows the record; the generic routes do not change it.
	var list struct {
		Items []struct{ ID, Kind string } `json:"items"`
	}
	admin.expect(http.StatusOK, "GET", "/api/v1/credentials?subject=organization:"+acme, nil, &list)
	if len(list.Items) != 1 || list.Items[0].Kind != "ad_account" {
		t.Fatalf("list %+v", list)
	}
	wantStatus(t, admin.do("DELETE", "/api/v1/credentials/"+list.Items[0].ID, nil), http.StatusUnprocessableEntity, "validation_failed")

	admin.expect(http.StatusNoContent, "DELETE", org, nil, nil)
	wantStatus(t, admin.do("DELETE", org, nil), http.StatusNotFound, "not_found")
	wantStatus(t, admin.do("POST", test, map[string]any{}), http.StatusNotFound, "not_found")
	if got := exec(`SELECT coalesce(string_agg(details::text, ' '), '') FROM audit_log`); strings.Contains(got, "Marker") {
		t.Error("the password is in the audit log")
	}
}
