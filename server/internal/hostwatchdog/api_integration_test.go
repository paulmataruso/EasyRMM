//go:build integration

package hostwatchdog

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

type apiResolver struct {
	users    map[uuid.UUID]*auth.User
	noStepUp bool
}

func (r *apiResolver) CheckStepUp(*auth.Session) error {
	if r.noStepUp {
		return errors.New("not stepped up")
	}
	return nil
}

func (r *apiResolver) Authenticate(_ context.Context, token string) (*auth.Session, *auth.User, error) {
	id, err := uuid.Parse(token)
	if err != nil || r.users[id] == nil {
		return nil, nil, auth.ErrInvalidSession
	}
	return &auth.Session{ID: uuid.New(), UserID: id, State: auth.StateActive}, r.users[id], nil
}

func (r *apiResolver) LoadPrincipal(_ context.Context, id uuid.UUID) (*rbac.Principal, error) {
	a := rbac.Assignment{Role: rbac.RoleSuperAdmin}
	if r.users[id].DisplayName == "tech" {
		a = rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: uuid.New()}
	}
	return rbac.NewPrincipal(id, []rbac.Assignment{a})
}

func TestRoutes(t *testing.T) {
	f := newFx(t)
	adminID, techID := uuid.New(), uuid.New()
	res := &apiResolver{users: map[uuid.UUID]*auth.User{
		adminID: {ID: adminID, Email: "root@example.com", DisplayName: "admin"},
		techID:  {ID: techID, Email: "tech@example.com", DisplayName: "tech"},
	}}
	s, err := httpapi.NewSessions(res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	f.svc.Register(mux, s)
	h := s.Load(mux)
	do := func(method, path, token, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: token})
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		return w
	}
	admin, tech := adminID.String(), techID.String()
	if w := do("GET", "/api/v1/updater/watchdog", tech, ""); w.Code != http.StatusForbidden {
		t.Errorf("a technician: %d", w.Code)
	}
	w := do("GET", "/api/v1/updater/watchdog", admin, "")
	var v View
	if err := json.Unmarshal(w.Body.Bytes(), &v); err != nil || w.Code != 200 || !v.Settings.Restart || !v.Settings.Reboot || !v.Settings.Check || !v.RequestsEnabled {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	if w := do("PUT", "/api/v1/updater/watchdog", admin, "{nope"); w.Code != http.StatusBadRequest {
		t.Errorf("bad JSON: %d", w.Code)
	}
	if w := do("PUT", "/api/v1/updater/watchdog", admin, `{"check":false}`); w.Code != 200 || !strings.Contains(w.Body.String(), `"check":false`) {
		t.Errorf("a switch: %d %s", w.Code, w.Body)
	}
	res.noStepUp = true
	if w := do("PUT", "/api/v1/updater/watchdog", admin, `{"heartbeatUrl":"https://hc-ping.com/x"}`); w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Errorf("the address without step-up: %d %s", w.Code, w.Body)
	}
	if w := do("PUT", "/api/v1/updater/watchdog", admin, `{"check":true}`); w.Code != 200 {
		t.Errorf("a switch needs no step-up: %d", w.Code)
	}
	res.noStepUp = false
	if w := do("PUT", "/api/v1/updater/watchdog", admin, `{"heartbeatUrl":"nonsense"}`); w.Code != http.StatusUnprocessableEntity && w.Code != http.StatusBadRequest {
		t.Errorf("a bad address: %d", w.Code)
	}
	if w := do("POST", "/api/v1/updater/watchdog/heartbeat-test", admin, ""); w.Code != http.StatusConflict {
		t.Errorf("a test with no address: %d", w.Code)
	}
	if w := do("PUT", "/api/v1/updater/watchdog", admin, `{"heartbeatUrl":"https://hc-ping.com/x"}`); w.Code != 200 || strings.Contains(w.Body.String(), "/x") {
		t.Errorf("the address with step-up: %d %s", w.Code, w.Body)
	}
	f.hostWrites(on, false, hostEvent{ID: "e1", At: time.Now(), Kind: "service_restarted", Severity: "warning", Service: "server", Summary: "restarted", Recovery: true})
	f.svc.now = time.Now
	if err := f.svc.Import(f.ctx); err != nil {
		t.Fatal(err)
	}
	if w := do("GET", "/api/v1/updater/watchdog", admin, ""); !strings.Contains(w.Body.String(), `"banner":[{`) {
		t.Errorf("no banner: %s", w.Body)
	}
	if w := do("POST", "/api/v1/updater/watchdog/acknowledge", admin, ""); w.Code != 200 || !strings.Contains(w.Body.String(), `"banner":[]`) {
		t.Errorf("acknowledge: %d %s", w.Code, w.Body)
	}
}
