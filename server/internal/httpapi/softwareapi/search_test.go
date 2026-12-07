package softwareapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/pkgsearch"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

type on struct{ v bool }

func (o on) Enabled(context.Context) (bool, error) { return o.v, nil }

func asRole(t *testing.T, role rbac.Role, target string) *http.Request {
	t.Helper()
	as := rbac.Assignment{Role: role}
	if role != rbac.RoleSuperAdmin {
		as.OrganizationID = uuid.New()
	}
	p, err := rbac.NewPrincipal(uuid.New(), []rbac.Assignment{as})
	if err != nil {
		t.Fatal(err)
	}
	r := httptest.NewRequest(http.MethodGet, target, nil)
	return r.WithContext(httpapi.WithTestIdentity(r.Context(), &httpapi.Identity{Principal: p, User: &auth.User{ID: uuid.New(), Email: "t@example.com"}}))
}

func search(t *testing.T, a *API, role rbac.Role, target string) (*httptest.ResponseRecorder, error) {
	t.Helper()
	w := httptest.NewRecorder()
	err := a.packageSearch(w, asRole(t, role, target))
	return w, err
}

func TestPackageSearchChecks(t *testing.T) {
	a := &API{search: pkgsearch.New(on{false}, nil, "t")}
	// No permission: a read-only user cannot search.
	if _, err := search(t, a, rbac.RoleReadOnly, "/x?source=choco&q=7zip"); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read-only: %v", err)
	}
	for _, target := range []string{
		"/x?source=pip&q=7zip", "/x?q=7zip", "/x?source=choco&q=a", "/x?source=choco&q=-rf",
		"/x?source=choco&q=7zip&deviceId=nope",
	} {
		_, err := search(t, a, rbac.RoleSuperAdmin, target)
		if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindInvalid {
			t.Errorf("%s: %v", target, err)
		}
	}
	// A source the server cannot answer, with no device search wired.
	if _, err := search(t, a, rbac.RoleSuperAdmin, "/x?source=apt&q=curl"); err == nil {
		t.Error("apt answered with no device search")
	}
}

func TestPackageSearchRoutes(t *testing.T) {
	a := &API{search: pkgsearch.New(on{false}, nil, "t")}
	// Lookups off: the shared shape, disabled, no call out.
	w, err := search(t, a, rbac.RoleSuperAdmin, "/x?source=choco&q=7zip")
	if err != nil {
		t.Fatal(err)
	}
	var got pkgsearch.Response
	if err = json.Unmarshal(w.Body.Bytes(), &got); err != nil || !got.Disabled || got.Results == nil || w.Header().Get("Cache-Control") != "no-store" {
		t.Errorf("%+v %v", got, err)
	}
	// Other sources, and any search that names a device, go to the device route.
	var seen struct {
		source, q string
		dev       uuid.UUID
	}
	a.UseDeviceSearch(func(_ context.Context, _ access.Caller, source, q string, d uuid.UUID) (*pkgsearch.Response, error) {
		seen.source, seen.q, seen.dev = source, q, d
		return &pkgsearch.Response{Results: []pkgsearch.Result{{ID: "curl", Source: source}}, Via: pkgsearch.ViaDevice}, nil
	})
	if _, err = search(t, a, rbac.RoleTechnician, "/x?source=apt&q=curl"); err != nil || seen.source != "apt" || seen.q != "curl" || seen.dev != uuid.Nil {
		t.Errorf("apt: %+v %v", seen, err)
	}
	id := uuid.New()
	if _, err = search(t, a, rbac.RoleTechnician, "/x?source=choco&q=7zip&deviceId="+id.String()); err != nil || seen.source != "choco" || seen.dev != id {
		t.Errorf("choco on a device: %+v %v", seen, err)
	}
	// With no index service, choco falls to the device route too.
	b := &API{}
	b.UseDeviceSearch(a.deviceSearch)
	if _, err = search(t, b, rbac.RoleSuperAdmin, "/x?source=choco&q=7zip"); err != nil {
		t.Error(err)
	}
}

func TestPackageSearchSettingNeedsSettingsManage(t *testing.T) {
	a := &API{}
	w := httptest.NewRecorder()
	if err := a.packageSearchSetting(w, asRole(t, rbac.RoleTechnician, "/x")); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("get: %v", err)
	}
	r := asRole(t, rbac.RoleTechnician, "/x")
	r.Body = http.NoBody
	if err := a.setPackageSearchSetting(w, r); err == nil {
		t.Error("an empty body was accepted")
	}
}
