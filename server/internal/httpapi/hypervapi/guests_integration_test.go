//go:build integration

package hypervapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

func TestGuestRoutes(t *testing.T) {
	inst := testdb.New(t)
	ctx := context.Background()
	id := func(sql string, args ...any) (out uuid.UUID) {
		if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(ctx, sql, args...).Scan(&out) }); err != nil {
			t.Fatal(err)
		}
		return
	}
	org := id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	site := id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	device := func(name string) uuid.UUID {
		key := make([]byte, 32)
		_, _ = rand.Read(key)
		return id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at) VALUES ($1, $2, $3, $3, 'windows', $4, now()) RETURNING id`, org, site, name, key)
	}
	host, guest := device("HV-1"), device("web-01")
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(ctx, `INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('b', 64), '{"system":{"serial":"SER-1"},"interfaces":[]}')`, guest)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	vm := uuid.NewString()
	svc := hyperv.NewGuests(inst.DB, audit.New(inst.DB, time.Now))
	data, _ := json.Marshal(map[string]any{"vms": []map[string]any{{"id": vm, "name": "web-01", "state": "running", "serial": "SER-1"}}})
	if err := inst.DB.InTx(ctx, database.System, func(tx pgx.Tx) error {
		return svc.Record(ctx, tx, "hyperv.inventory", host, org, site, data)
	}); err != nil {
		t.Fatal(err)
	}

	uid := id(`INSERT INTO users (email, display_name) VALUES ('admin@example.com', 'admin') RETURNING id`)
	res := &stableResolver{user: &auth.User{ID: uid, Email: "admin@example.com", DisplayName: "admin"}, org: org, session: uuid.New()}
	sessions, err := httpapi.NewSessions(res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	NewGuests(svc, sessions).Register(mux)
	handler := sessions.Load(mux)
	do := func(method, path, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, path, bytes.NewBufferString(body))
		req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: uid.String()})
		req.Header.Set("Sec-Fetch-Site", "same-origin")
		req.Header.Set("Content-Type", "application/json")
		w := httptest.NewRecorder()
		handler.ServeHTTP(w, req)
		return w
	}
	base := "/api/v1/hyperv/hosts/" + host.String()

	if w := do("GET", base+"/guests", ""); w.Code != 200 || !strings.Contains(w.Body.String(), `"linkState":"proposed"`) || !strings.Contains(w.Body.String(), guest.String()) {
		t.Fatalf("host list: %d %s", w.Code, w.Body)
	}
	link := `{"decision":"link","guestDeviceId":"` + guest.String() + `"}`
	res.noStepUp = true
	if w := do("POST", base+"/vms/"+vm+"/guest-link", link); w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Errorf("a link needs a step-up: %d %s", w.Code, w.Body)
	}
	if w := do("POST", base+"/vms/"+vm+"/guest-link", `{"decision":"refuse","guestDeviceId":"`+guest.String()+`"}`); w.Code != http.StatusNoContent {
		t.Errorf("Not this device needs no step-up: %d %s", w.Code, w.Body)
	}
	res.noStepUp = false
	if w := do("POST", base+"/vms/"+vm+"/guest-link", `{"decision":"bogus"}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("bad decision: %d", w.Code)
	}
	if w := do("POST", base+"/vms/not-a-guid/guest-link", link); w.Code != http.StatusNotFound {
		t.Errorf("bad VM: %d", w.Code)
	}
	if w := do("POST", base+"/vms/"+vm+"/guest-link", link); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a refused computer is not a candidate any more: %d %s", w.Code, w.Body)
	}
	// Refused is not proposed again, and the computer's page shows nothing for it.
	if w := do("GET", "/api/v1/devices/"+guest.String()+"/hyperv/guest-link", ""); w.Code != 200 || !strings.Contains(w.Body.String(), `"proposed":[]`) || !strings.Contains(w.Body.String(), `"linked":null`) {
		t.Errorf("guest side: %d %s", w.Code, w.Body)
	}
	if w := do("GET", "/api/v1/organizations/"+org.String()+"/hyperv/vms?siteId="+site.String(), ""); w.Code != 200 || !strings.Contains(w.Body.String(), `"vmName":"web-01"`) {
		t.Errorf("organization list: %d %s", w.Code, w.Body)
	}
	if w := do("GET", "/api/v1/organizations/"+org.String()+"/hyperv/vms?siteId=x", ""); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("bad site: %d", w.Code)
	}
	if w := do("GET", "/api/v1/organizations/"+uuid.NewString()+"/hyperv/vms", ""); w.Code != http.StatusNotFound {
		t.Errorf("another organization: %d", w.Code)
	}
}
