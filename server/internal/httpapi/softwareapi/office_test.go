package softwareapi

import (
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/office"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func officeRequest(t *testing.T, target string, role rbac.Role, org uuid.UUID) (*httptest.ResponseRecorder, error) {
	t.Helper()
	r := httptest.NewRequest(http.MethodGet, target, nil)
	if role != "" {
		p, err := rbac.NewPrincipal(uuid.New(), []rbac.Assignment{{Role: role, OrganizationID: org}})
		if err != nil {
			t.Fatal(err)
		}
		r = r.WithContext(httpapi.WithTestIdentity(r.Context(), &httpapi.Identity{Principal: p, User: &auth.User{}}))
	}
	w := httptest.NewRecorder()
	return w, (&API{}).officeOptionsHandler(w, r)
}

func TestOfficeOptionsAuthz(t *testing.T) {
	org := uuid.New()
	// Every role that holds software.view may read; no identity or a role
	// without the permission may not.
	for _, role := range []rbac.Role{rbac.RoleSuperAdmin, rbac.RoleOrgAdmin, rbac.RoleTechnician, rbac.RoleReadOnly, rbac.RoleKeyReader} {
		org := org
		if role == rbac.RoleSuperAdmin {
			org = uuid.Nil
		}
		{
			has := false
			for _, p := range rbac.Roles[role].Permissions {
				has = has || p == rbac.PermSoftwareView
			}
			w, err := officeRequest(t, "/api/v1/software/office/options", role, org)
			switch {
			case has && err != nil:
				t.Errorf("%s: %v", role, err)
			case has && w.Code != http.StatusOK:
				t.Errorf("%s: status %d", role, w.Code)
			case !has && !errors.Is(err, apperr.ErrForbidden):
				t.Errorf("%s: want forbidden, got %v", role, err)
			}
		}
	}
	if _, err := officeRequest(t, "/api/v1/software/office/options", "", uuid.Nil); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("no identity: %v", err)
	}
}

func TestOfficeOptionsBody(t *testing.T) {
	w, err := officeRequest(t, "/api/v1/software/office/options", rbac.RoleTechnician, uuid.New())
	if err != nil {
		t.Fatal(err)
	}
	var o office.Options
	if err := json.Unmarshal(w.Body.Bytes(), &o); err != nil {
		t.Fatal(err)
	}
	if len(o.Products) == 0 || !o.FeedStale || o.FeedAsOf != "" {
		t.Errorf("fallback body: %d products stale=%v asOf=%q", len(o.Products), o.FeedStale, o.FeedAsOf)
	}
	if w.Header().Get("Cache-Control") != "no-store" {
		t.Error("cache header")
	}
	// The body keys the console reads.
	var raw map[string]json.RawMessage
	_ = json.Unmarshal(w.Body.Bytes(), &raw)
	for _, k := range []string{"families", "products", "channels", "languages", "excludeApps", "removeOld", "maxLanguages", "defaultKmsPort", "feedAsOf", "feedStale"} {
		if _, ok := raw[k]; !ok {
			t.Errorf("missing key %s", k)
		}
	}
}

func TestOfficeOptionsParametersAndSource(t *testing.T) {
	if _, err := officeRequest(t, "/api/v1/software/office/options?q=x", rbac.RoleTechnician, uuid.New()); err == nil {
		t.Error("parameters accepted")
	}
	a := &API{}
	a.UseOfficeOptions(func() office.Options { return office.Options{FeedAsOf: "2026-12-07T00:00:00Z"} })
	r := httptest.NewRequest(http.MethodGet, "/api/v1/software/office/options", nil)
	p, _ := rbac.NewPrincipal(uuid.New(), []rbac.Assignment{{Role: rbac.RoleSuperAdmin}})
	r = r.WithContext(httpapi.WithTestIdentity(r.Context(), &httpapi.Identity{Principal: p, User: &auth.User{}}))
	w := httptest.NewRecorder()
	if err := a.officeOptionsHandler(w, r); err != nil || !json.Valid(w.Body.Bytes()) {
		t.Fatal(err)
	}
	var o office.Options
	_ = json.Unmarshal(w.Body.Bytes(), &o)
	if o.FeedAsOf != "2026-12-07T00:00:00Z" {
		t.Errorf("custom source not used: %+v", o.FeedAsOf)
	}
}
