//go:build integration

package app_test

import (
	"context"
	"net/http"
	"strings"
	"testing"
	"time"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// The shared saved RDP credential over HTTP (ADR-0079 slice 4): the
// organization's switch needs a fresh second factor, a shared credential cannot
// be saved while it is off, and the list says what the caller may do with it.
func TestHTTPSharedRDPCredential(t *testing.T) {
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
			VALUES ($1, $2, 'WIN-SRV', 'WIN-SRV', 'windows', 'node//rdpshared1', true) RETURNING id`, acme, site.ID).Scan(&win)
	}); err != nil {
		t.Fatal(err)
	}
	settings := "/api/v1/organizations/" + acme + "/rdp-credentials-settings"
	base := "/api/v1/devices/" + win + "/rdp-credentials"
	shared := map[string]string{"scope": "device", "label": "Local admin", "domain": "", "username": "Administrator", "password": "S3cret shared!"}

	var st struct {
		SharedEnabled bool `json:"sharedEnabled"`
	}
	admin.expect(http.StatusOK, "GET", settings, nil, &st)
	if st.SharedEnabled {
		t.Fatal("the shared level starts on")
	}
	wantStatus(t, admin.do("PUT", settings, map[string]bool{"sharedEnabled": true}), http.StatusUnauthorized, "step_up_required")
	// An organization that is not an id, and a body that is not the switch, are refused before anything is read.
	notAnID := "/api/v1/organizations/not-an-id/rdp-credentials-settings"
	if r := admin.do("GET", notAnID, nil); r.status < 400 || r.status >= 500 {
		t.Fatalf("GET of an organization that is not an id: %d", r.status)
	}
	if r := admin.do("PUT", notAnID, map[string]bool{"sharedEnabled": true}); r.status < 400 || r.status >= 500 {
		t.Fatalf("PUT of an organization that is not an id: %d", r.status)
	}
	if r := admin.do("PUT", settings, "on"); r.status < 400 || r.status >= 500 {
		t.Fatalf("a switch that is not an object: %d", r.status)
	}
	admin.expect(http.StatusOK, "POST", "/api/v1/auth/step-up/totp", map[string]string{"code": code(t, secret, time.Now().Add(30*time.Second))}, nil)

	// Off: a shared credential is refused.
	if r := admin.do("PUT", base, shared); r.status != http.StatusUnprocessableEntity {
		t.Fatalf("saved while off: %d %s", r.status, r.body)
	}
	admin.expect(http.StatusOK, "PUT", settings, map[string]bool{"sharedEnabled": true}, &st)
	if !st.SharedEnabled {
		t.Fatal("the switch did not turn on")
	}
	r := admin.expect(http.StatusOK, "PUT", base, shared, nil)
	if strings.Contains(string(r.body), "S3cret") || strings.Contains(strings.ToLower(string(r.body)), "password") {
		t.Errorf("the save answered with the password: %s", r.body)
	}
	var list struct {
		Credentials     []map[string]any `json:"credentials"`
		SharedEnabled   bool             `json:"sharedEnabled"`
		CanManageShared bool             `json:"canManageShared"`
		CanUseShared    bool             `json:"canUseShared"`
	}
	g := admin.expect(http.StatusOK, "GET", base, nil, &list)
	if len(list.Credentials) != 1 || list.Credentials[0]["scope"] != "device" || !list.SharedEnabled || !list.CanManageShared || !list.CanUseShared {
		t.Fatalf("list: %s", g.body)
	}
	if strings.Contains(strings.ToLower(string(g.body)), "\"password") || strings.Contains(string(g.body), "sealed") {
		t.Errorf("the list shows more than it should: %s", g.body)
	}
	bad := map[string]string{"scope": "everyone", "username": "u", "password": "x"}
	if r := admin.do("PUT", base, bad); r.status != http.StatusUnprocessableEntity {
		t.Errorf("unknown scope: %d %s", r.status, r.body)
	}
	id, _ := list.Credentials[0]["id"].(string)
	if r := admin.do("DELETE", base+"/"+id, nil); r.status != http.StatusNoContent {
		t.Errorf("delete: %d %s", r.status, r.body)
	}
	admin.expect(http.StatusOK, "PUT", settings, map[string]bool{"sharedEnabled": false}, &st)
	if st.SharedEnabled {
		t.Error("the switch did not turn off")
	}
}
