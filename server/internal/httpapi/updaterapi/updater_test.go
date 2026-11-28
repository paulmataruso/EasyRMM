package updaterapi

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

type resolver struct{ users map[uuid.UUID]*auth.User }

func (r *resolver) Authenticate(_ context.Context, token string) (*auth.Session, *auth.User, error) {
	id, err := uuid.Parse(token)
	if err != nil || r.users[id] == nil {
		return nil, nil, auth.ErrInvalidSession
	}
	return &auth.Session{ID: uuid.New(), UserID: id, State: auth.StateActive}, r.users[id], nil
}

func (r *resolver) LoadPrincipal(_ context.Context, id uuid.UUID) (*rbac.Principal, error) {
	a := rbac.Assignment{Role: rbac.RoleSuperAdmin}
	if r.users[id].DisplayName == "tech" {
		a = rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: uuid.New()}
	}
	return rbac.NewPrincipal(id, []rbac.Assignment{a})
}

type auditor struct{ events []audit.Event }

func (a *auditor) Record(_ context.Context, e audit.Event) error {
	a.events = append(a.events, e)
	return nil
}

type fixture struct {
	status, requests string
	handler          http.Handler
	admin, tech      string
	audit            *auditor
}

func newFixture(t *testing.T, withRequests bool) *fixture {
	t.Helper()
	f := &fixture{status: t.TempDir(), audit: &auditor{}}
	if withRequests {
		f.requests = t.TempDir()
	}
	adminID, techID := uuid.New(), uuid.New()
	res := &resolver{users: map[uuid.UUID]*auth.User{
		adminID: {ID: adminID, Email: "root@example.com", DisplayName: "admin"},
		techID:  {ID: techID, Email: "tech@example.com", DisplayName: "tech"},
	}}
	s, err := httpapi.NewSessions(res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	New(f.status, f.requests, "v1.2.3", f.audit).Register(mux)
	f.handler = s.Load(mux)
	f.admin, f.tech = adminID.String(), techID.String()
	return f
}

func (f *fixture) do(method, path, token, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	if token != "" {
		req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: token})
	}
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, req)
	return w
}

func TestStatusNotInstalled(t *testing.T) {
	f := newFixture(t, true)
	w := f.do("GET", "/api/v1/updater/status", f.admin, "")
	var got Response
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if w.Code != 200 || got.Installed || got.Held || got.Version != "v1.2.3" || !got.RequestsEnabled {
		t.Fatalf("%d %+v", w.Code, got)
	}
}

func TestStatusInstalled(t *testing.T) {
	f := newFixture(t, false)
	doc := `{"running":"v1.2.3","previous":"v1.2.2","channel":"stable","updated":"2026-11-28T10:00:00Z",
	 "attempt":{"id":"a","action":"upgrade","by":"automatic","from":"v1.2.3","to":"v1.3.0","step":"backup","result":"running","started":"2026-11-28T10:00:00Z"},
	 "rollback":{"to":"v1.2.2","since":"2026-11-27T10:00:00Z","until":"2026-11-29T10:00:00Z"},
	 "needsRoom":{"version":"v1.3.0","short":5,"path":"/srv"},"cutShort":{"version":"v1.3.0","times":2,"last":"reboot"}}`
	if err := os.WriteFile(filepath.Join(f.status, "status.json"), []byte(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(f.status, "hold"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	w := f.do("GET", "/api/v1/updater/status", f.admin, "")
	var got Response
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if !got.Installed || !got.Held || got.RequestsEnabled || got.Running != "v1.2.3" || got.Previous != "v1.2.2" || got.Channel != "stable" ||
		got.Attempt == nil || got.Attempt.Step != "backup" || got.Attempt.To != "v1.3.0" ||
		got.Rollback == nil || got.Rollback.To != "v1.2.2" || got.NeedsRoom == nil || got.NeedsRoom.Short != 5 ||
		got.CutShort == nil || got.CutShort.Times != 2 || got.Updated == nil {
		t.Fatalf("%+v", got)
	}
}

func TestStatusCorrupt(t *testing.T) {
	f := newFixture(t, false)
	if err := os.WriteFile(filepath.Join(f.status, "status.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	if w := f.do("GET", "/api/v1/updater/status", f.admin, ""); w.Code != 500 {
		t.Fatalf("%d", w.Code)
	}
}

func TestRequests(t *testing.T) {
	for _, c := range []struct{ action, body, version string }{
		{"upgrade", `{"action":"upgrade"}`, ""},
		{"upgrade", `{"action":"upgrade","version":"v1.3.0"}`, "v1.3.0"},
		{"rollback", `{"action":"rollback"}`, ""},
	} {
		f := newFixture(t, true)
		w := f.do("POST", "/api/v1/updater/request", f.admin, c.body)
		var got map[string]string
		_ = json.Unmarshal(w.Body.Bytes(), &got)
		if w.Code != 202 || got["id"] == "" {
			t.Fatalf("%s: %d %s", c.body, w.Code, w.Body)
		}
		data, err := os.ReadFile(filepath.Join(f.requests, got["id"]+".json"))
		if err != nil {
			t.Fatal(err)
		}
		var req fileRequest
		if err := json.Unmarshal(data, &req); err != nil {
			t.Fatal(err)
		}
		if req.ID != got["id"] || req.Action != c.action || req.Version != c.version || req.By != "root@example.com" {
			t.Errorf("%+v", req)
		}
		if entries, _ := os.ReadDir(f.requests); len(entries) != 1 {
			t.Errorf("leftover files: %v", entries)
		}
		if len(f.audit.events) != 1 || f.audit.events[0].Action != "updater."+c.action+"_requested" {
			t.Errorf("audit: %+v", f.audit.events)
		}
	}
}

func TestRequestRefused(t *testing.T) {
	f := newFixture(t, true)
	for _, body := range []string{`{"action":"reboot"}`, `{}`, `nope`, `{"action":"upgrade","version":"../x"}`} {
		if w := f.do("POST", "/api/v1/updater/request", f.admin, body); w.Code != 400 {
			t.Errorf("%s: %d", body, w.Code)
		}
	}
	if entries, _ := os.ReadDir(f.requests); len(entries) != 0 || len(f.audit.events) != 0 {
		t.Error("a refused request wrote something")
	}
}

func TestRequestsNotConfigured(t *testing.T) {
	f := newFixture(t, false)
	w := f.do("POST", "/api/v1/updater/request", f.admin, `{"action":"upgrade"}`)
	var got struct {
		Error struct{ Code, Message string }
	}
	_ = json.Unmarshal(w.Body.Bytes(), &got)
	if w.Code != 404 || got.Error.Code != "updater_requests_unavailable" {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
}

func TestRequestsDirMissing(t *testing.T) {
	f := newFixture(t, true)
	_ = os.Remove(f.requests)
	if w := f.do("POST", "/api/v1/updater/request", f.admin, `{"action":"upgrade"}`); w.Code != 404 {
		t.Fatalf("%d", w.Code)
	}
}

func TestPermissions(t *testing.T) {
	f := newFixture(t, true)
	for _, c := range []struct {
		method, path, body string
	}{
		{"GET", "/api/v1/updater/status", ""},
		{"POST", "/api/v1/updater/request", `{"action":"upgrade"}`},
	} {
		if w := f.do(c.method, c.path, f.tech, c.body); w.Code != 403 {
			t.Errorf("technician %s: %d", c.path, w.Code)
		}
		if w := f.do(c.method, c.path, "", c.body); w.Code != 401 {
			t.Errorf("anonymous %s: %d", c.path, w.Code)
		}
	}
	if entries, _ := os.ReadDir(f.requests); len(entries) != 0 {
		t.Error("a forbidden request wrote a file")
	}
}
