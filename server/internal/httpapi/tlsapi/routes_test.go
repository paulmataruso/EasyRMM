package tlsapi

import (
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// serve sends one request through the routes as a user with role (nil: nobody signed in).
func serve(t *testing.T, a *API, role *rbac.Role, method, path string) *httptest.ResponseRecorder {
	t.Helper()
	mux := http.NewServeMux()
	a.Register(mux)
	req := httptest.NewRequest(method, path, nil)
	if role != nil {
		uid := uuid.New()
		as := rbac.Assignment{Role: *role}
		if *role != rbac.RoleSuperAdmin {
			as.OrganizationID = uuid.New()
		}
		p, err := rbac.NewPrincipal(uid, []rbac.Assignment{as})
		if err != nil {
			t.Fatal(err)
		}
		id := &httpapi.Identity{User: &auth.User{ID: uid, Email: "who@example.com", Status: "active"},
			Session: &auth.Session{State: auth.StateActive, ID: uuid.New(), UserID: uid}, Principal: p, Scope: auth.DataScope(p)}
		req = req.WithContext(httpapi.WithTestIdentity(req.Context(), id))
	}
	w := httptest.NewRecorder()
	mux.ServeHTTP(w, req)
	return w
}

// TestRoutesOfAServerThatDoesNotObtainItsCertificates: in a mode where the certificates come from elsewhere
// the page says so, lists the names that may move, and every action answers "not found".
func TestRoutesOfAServerThatDoesNotObtainItsCertificates(t *testing.T) {
	super, tech := rbac.RoleSuperAdmin, rbac.RoleTechnician
	a := New(nil, "offload").WithNames([]string{"rmm.example.com", "mesh.example.com"})

	w := serve(t, a, &super, "GET", "/api/v1/settings/certificates")
	var got response
	if err := json.Unmarshal(w.Body.Bytes(), &got); err != nil || w.Code != http.StatusOK {
		t.Fatalf("get: %d %s", w.Code, w.Body)
	}
	if got.Mode != "offload" || got.Managed || got.CanAcme || got.Status != nil || len(got.Names) != 2 {
		t.Errorf("page: %+v", got)
	}
	// No names is an empty list, not null.
	w = serve(t, New(nil, "offload"), &super, "GET", "/api/v1/settings/certificates")
	if !json.Valid(w.Body.Bytes()) || !strings.Contains(w.Body.String(), `"names":[]`) {
		t.Errorf("no names: %s", w.Body)
	}

	for _, tc := range []struct {
		name, method, path string
		role               *rbac.Role
		want               int
	}{
		{"retry", "POST", "/api/v1/settings/certificates/rmm.example.com/retry", &super, http.StatusNotFound},
		{"order anyway", "POST", "/api/v1/settings/certificates/rmm.example.com/order-anyway", &super, http.StatusNotFound},
		{"check", "POST", "/api/v1/settings/certificates/rmm.example.com/check", &super, http.StatusNotFound},
		{"the page as a technician", "GET", "/api/v1/settings/certificates", &tech, http.StatusForbidden},
		{"retry as a technician", "POST", "/api/v1/settings/certificates/rmm.example.com/retry", &tech, http.StatusForbidden},
		{"check as a technician", "POST", "/api/v1/settings/certificates/rmm.example.com/check", &tech, http.StatusForbidden},
		{"the page signed out", "GET", "/api/v1/settings/certificates", nil, http.StatusUnauthorized},
		{"retry signed out", "POST", "/api/v1/settings/certificates/rmm.example.com/retry", nil, http.StatusUnauthorized},
	} {
		t.Run(tc.name, func(t *testing.T) {
			if w := serve(t, a, tc.role, tc.method, tc.path); w.Code != tc.want {
				t.Errorf("%d %s", w.Code, w.Body)
			}
		})
	}
}
