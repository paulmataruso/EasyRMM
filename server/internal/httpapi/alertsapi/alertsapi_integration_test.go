//go:build integration

package alertsapi

import (
	"bytes"
	"context"
	"encoding/json"
	"io"
	"log/slog"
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
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// The real monitoring service on a real database behind the real routes.
type rig struct {
	t        *testing.T
	db       *database.DB
	mux      *http.ServeMux
	identity *httpapi.Identity
	acme     uuid.UUID
	hq       uuid.UUID
	device   uuid.UUID
}

func (r *rig) id(sql string, args ...any) (id uuid.UUID) {
	r.t.Helper()
	if err := r.db.InTx(context.Background(), database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(context.Background(), sql, args...).Scan(&id)
	}); err != nil {
		r.t.Fatal(err)
	}
	return id
}

func newRig(t *testing.T) *rig {
	t.Helper()
	inst := testdb.New(t)
	r := &rig{t: t, db: inst.DB}
	r.acme = r.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	r.hq = r.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, r.acme)
	r.device = r.id(`INSERT INTO devices (organization_id, site_id, name, agent_last_seen_at) VALUES ($1, $2, 'pc-01', now()) RETURNING id`, r.acme, r.hq)
	svc := monitoring.New(inst.DB, audit.New(inst.DB, nil), 24*time.Hour, 24*time.Hour, slog.New(slog.NewTextHandler(io.Discard, nil)))
	inner := http.NewServeMux()
	New(svc).Register(inner)
	r.mux = http.NewServeMux()
	r.mux.HandleFunc("/", func(w http.ResponseWriter, req *http.Request) {
		if r.identity != nil {
			req = req.WithContext(httpapi.WithTestIdentity(req.Context(), r.identity))
		}
		inner.ServeHTTP(w, req)
	})
	r.as(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: r.acme})
	return r
}

func (r *rig) as(a rbac.Assignment) {
	r.t.Helper()
	uid := uuid.New()
	r.id(`INSERT INTO users (id, email, display_name) VALUES ($1, $2, 'U') RETURNING id`, uid, uid.String()+"@example.com")
	p, err := rbac.NewPrincipal(uid, []rbac.Assignment{a})
	if err != nil {
		r.t.Fatal(err)
	}
	r.identity = &httpapi.Identity{User: &auth.User{ID: uid, Email: uid.String() + "@example.com", Status: "active"},
		Session: &auth.Session{State: auth.StateActive, ID: uuid.New(), UserID: uid}, Principal: p, Scope: auth.DataScope(p)}
}

func (r *rig) do(method, path string, body any) *httptest.ResponseRecorder {
	r.t.Helper()
	var rd io.Reader
	if body != nil {
		raw, _ := json.Marshal(body)
		rd = bytes.NewReader(raw)
	}
	req := httptest.NewRequest(method, path, rd)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	w := httptest.NewRecorder()
	r.mux.ServeHTTP(w, req)
	return w
}

func TestAlertRoutes(t *testing.T) {
	r := newRig(t)
	someID := uuid.NewString()

	// A policy made, read, changed, listed and deleted through the routes.
	w := r.do("POST", "/api/v1/alert-policies", map[string]any{"organizationId": r.acme, "siteId": r.hq, "name": "HQ memory", "kind": "memory", "threshold": 25, "minutes": 5, "severity": "warning"})
	var p monitoring.Policy
	if err := json.Unmarshal(w.Body.Bytes(), &p); err != nil || w.Code != http.StatusCreated {
		t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	policy := "/api/v1/alert-policies/" + p.ID.String()
	if w := r.do("GET", policy, nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "HQ memory") {
		t.Errorf("get: %d %s", w.Code, w.Body)
	}
	if w := r.do("GET", policy+"/slow-devices", nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"total"`) {
		t.Errorf("slow devices: %d %s", w.Code, w.Body)
	}
	if w := r.do("PATCH", policy, map[string]any{"minutes": 3}); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"minutes":3`) {
		t.Errorf("patch: %d %s", w.Code, w.Body)
	}
	for _, q := range []string{"", "?organizationId=" + r.acme.String()} {
		if w := r.do("GET", "/api/v1/alert-policies"+q, nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "HQ memory") {
			t.Errorf("list %q: %d %s", q, w.Code, w.Body)
		}
	}

	// An alert, as the monitor raises one, and what a person does to it.
	alert := r.id(`INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, value, last_value)
		VALUES ($1, $2, 'HQ memory', 'memory', 25, 3, 'warning', 30, 30) RETURNING id`, p.ID, r.device)
	one := "/api/v1/alerts/" + alert.String()
	for _, q := range []string{"", "?status=active", "?deviceId=" + r.device.String(), "?organizationId=" + r.acme.String(), "?siteId=" + r.hq.String(),
		"?severity=warning", "?policyId=" + p.ID.String(), "?subject=", "?before=999999999&limit=5"} {
		if w := r.do("GET", "/api/v1/alerts"+q, nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), alert.String()) {
			t.Errorf("list %q: %d %s", q, w.Code, w.Body)
		}
	}
	for _, path := range []string{"/api/v1/alerts/summary", "/api/v1/alerts/devices", "/api/v1/alerts/suppressions", one, one + "/metrics"} {
		if w := r.do("GET", path, nil); w.Code != http.StatusOK {
			t.Errorf("GET %s: %d %s", path, w.Code, w.Body)
		}
	}
	if w := r.do("POST", one+"/acknowledge", nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "acknowledged") {
		t.Errorf("acknowledge: %d %s", w.Code, w.Body)
	}
	if w := r.do("POST", one+"/resolve", nil); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), "resolved") {
		t.Errorf("resolve: %d %s", w.Code, w.Body)
	}

	// Silencing an alert: a suppression of what raised it, listed for the device, and lifted again.
	second := r.id(`INSERT INTO alerts (policy_id, device_id, name, kind, threshold, minutes, severity, value, last_value)
		VALUES ($1, $2, 'HQ memory', 'memory', 25, 3, 'warning', 31, 31) RETURNING id`, p.ID, r.device)
	if w := r.do("POST", "/api/v1/alerts/"+second.String()+"/suppress", map[string]any{"reason": strings.Repeat("x", 501)}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("suppress with a long reason: %d %s", w.Code, w.Body)
	}
	if w := r.do("POST", "/api/v1/alerts/"+second.String()+"/suppress", map[string]any{"reason": "planned work"}); w.Code != http.StatusOK {
		t.Fatalf("suppress: %d %s", w.Code, w.Body)
	}
	w = r.do("GET", "/api/v1/alerts/suppressions?deviceId="+r.device.String(), nil)
	var sup struct{ Items []monitoring.Suppression }
	if err := json.Unmarshal(w.Body.Bytes(), &sup); err != nil || w.Code != http.StatusOK || len(sup.Items) != 1 {
		t.Fatalf("suppressions of a device: %d %s", w.Code, w.Body)
	}
	lift := "/api/v1/alerts/suppressions/" + sup.Items[0].ID.String()
	if w := r.do("DELETE", lift, nil); w.Code != http.StatusNoContent {
		t.Errorf("lift: %d %s", w.Code, w.Body)
	}
	if w := r.do("DELETE", lift, nil); w.Code != http.StatusNotFound {
		t.Errorf("lift twice: %d", w.Code)
	}

	// Every route refuses a malformed identifier or filter, and says "not found" for what is not there.
	for _, tc := range []struct {
		method, path string
		body         any
		want         int
	}{
		{"GET", "/api/v1/alerts?deviceId=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?organizationId=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?siteId=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?groupId=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?policyId=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?before=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?limit=0", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?limit=501", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts?status=bogus", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts/suppressions?deviceId=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alert-policies?organizationId=x", nil, http.StatusUnprocessableEntity},
		{"GET", "/api/v1/alerts/nope", nil, http.StatusNotFound},
		{"GET", "/api/v1/alerts/nope/metrics", nil, http.StatusNotFound},
		{"POST", "/api/v1/alerts/nope/acknowledge", nil, http.StatusNotFound},
		{"POST", "/api/v1/alerts/nope/resolve", nil, http.StatusNotFound},
		{"POST", "/api/v1/alerts/nope/suppress", map[string]any{}, http.StatusNotFound},
		{"DELETE", "/api/v1/alerts/suppressions/nope", nil, http.StatusNotFound},
		{"GET", "/api/v1/alert-policies/nope", nil, http.StatusNotFound},
		{"GET", "/api/v1/alert-policies/nope/slow-devices", nil, http.StatusNotFound},
		{"PATCH", "/api/v1/alert-policies/nope", map[string]any{}, http.StatusNotFound},
		{"DELETE", "/api/v1/alert-policies/nope", nil, http.StatusNotFound},
		{"GET", "/api/v1/alerts/" + someID, nil, http.StatusNotFound},
		{"GET", "/api/v1/alerts/" + someID + "/metrics", nil, http.StatusNotFound},
		{"POST", "/api/v1/alerts/" + someID + "/acknowledge", nil, http.StatusNotFound},
		{"POST", "/api/v1/alerts/" + someID + "/resolve", nil, http.StatusNotFound},
		{"POST", "/api/v1/alerts/" + someID + "/suppress", map[string]any{"reason": "x"}, http.StatusNotFound},
		{"DELETE", "/api/v1/alerts/suppressions/" + someID, nil, http.StatusNotFound},
		{"GET", "/api/v1/alert-policies/" + someID, nil, http.StatusNotFound},
		{"GET", "/api/v1/alert-policies/" + someID + "/slow-devices", nil, http.StatusNotFound},
		{"PATCH", "/api/v1/alert-policies/" + someID, map[string]any{"minutes": 3}, http.StatusNotFound},
		{"DELETE", "/api/v1/alert-policies/" + someID, nil, http.StatusNotFound},
		{"POST", "/api/v1/alert-policies", map[string]any{"bogus": 1}, http.StatusUnprocessableEntity},
		{"PATCH", policy, map[string]any{"bogus": 1}, http.StatusUnprocessableEntity},
		{"POST", one + "/suppress", map[string]any{"bogus": 1}, http.StatusUnprocessableEntity},
		{"POST", "/api/v1/alert-policies", map[string]any{"organizationId": r.acme, "name": "x", "kind": "cpu", "minutes": 5, "severity": "warning"}, http.StatusUnprocessableEntity},
	} {
		if w := r.do(tc.method, tc.path, tc.body); w.Code != tc.want {
			t.Errorf("%s %s: %d %s, want %d", tc.method, tc.path, w.Code, w.Body, tc.want)
		}
	}

	if w := r.do("DELETE", policy, nil); w.Code != http.StatusNoContent {
		t.Errorf("delete: %d %s", w.Code, w.Body)
	}

	// Another organization's people see none of it.
	r.as(rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: r.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)})
	if w := r.do("GET", one, nil); w.Code != http.StatusNotFound {
		t.Errorf("another organization's alert: %d", w.Code)
	}
	r.identity = nil
	if w := r.do("GET", "/api/v1/alerts", nil); w.Code != http.StatusUnauthorized {
		t.Errorf("signed out: %d", w.Code)
	}
}
