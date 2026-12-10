package winutilapi

import (
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winutil"
)

func newAPI(t *testing.T) *API {
	t.Helper()
	c, err := winutil.Load()
	if err != nil {
		t.Fatal(err)
	}
	// A service with no database: the handlers under test answer before they reach it.
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	js := jobs.New(nil, audit.New(nil, time.Now), jobkeys.Static(priv), time.Hour, time.Hour, slog.New(slog.NewTextHandler(io.Discard, nil)))
	return New(winutil.New(nil, js, c))
}

func request(t *testing.T, method, target, body string, role rbac.Role, org uuid.UUID) *http.Request {
	t.Helper()
	r := httptest.NewRequest(method, target, strings.NewReader(body))
	r.Header.Set("Content-Type", "application/json")
	if role != "" {
		p, err := rbac.NewPrincipal(uuid.New(), []rbac.Assignment{{Role: role, OrganizationID: org}})
		if err != nil {
			t.Fatal(err)
		}
		r = r.WithContext(httpapi.WithTestIdentity(r.Context(), &httpapi.Identity{Principal: p, User: &auth.User{}}))
	}
	return r
}

func TestCatalogIsForAnyoneWhoMaySeeDevices(t *testing.T) {
	a := newAPI(t)
	org := uuid.New()
	for _, role := range []rbac.Role{rbac.RoleOrgAdmin, rbac.RoleTechnician, rbac.RoleReadOnly} {
		w := httptest.NewRecorder()
		if err := a.catalog(w, request(t, "GET", "/api/v1/winutil/catalog", "", role, org)); err != nil || w.Code != http.StatusOK {
			t.Fatalf("%s: %v %d", role, err, w.Code)
		}
	}
	w := httptest.NewRecorder()
	if err := a.catalog(w, request(t, "GET", "/api/v1/winutil/catalog", "", rbac.RoleOrgAdmin, org)); err != nil {
		t.Fatal(err)
	}
	var body struct {
		Catalog string
		Commit  string
		Items   []map[string]any
		Apps    []map[string]any
		Omitted []map[string]any
		Presets map[string][]string
		Tabs    []map[string]string
	}
	if err := json.Unmarshal(w.Body.Bytes(), &body); err != nil {
		t.Fatal(err)
	}
	if body.Catalog == "" || len(body.Commit) != 40 || len(body.Items) < 100 || len(body.Apps) < 200 || len(body.Omitted) == 0 || len(body.Tabs) != 6 || body.Presets["Standard"] == nil {
		t.Errorf("catalog: %s %d items %d apps %d omitted %d tabs", body.Catalog, len(body.Items), len(body.Apps), len(body.Omitted), len(body.Tabs))
	}
	// The runner's entries stay on the server: the console is given labels and flags, never scripts.
	if strings.Contains(w.Body.String(), "Invoke-WinUtilExplorerUpdate") || strings.Contains(w.Body.String(), "InvokeScript") {
		t.Error("the catalog carries upstream's scripts")
	}
	if err := a.catalog(httptest.NewRecorder(), request(t, "GET", "/api/v1/winutil/catalog", "", "", uuid.Nil)); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("no identity: %v", err)
	}
	if err := a.catalog(httptest.NewRecorder(), request(t, "GET", "/api/v1/winutil/catalog?x=1", "", rbac.RoleReadOnly, org)); !errors.Is(err, apperr.ErrInvalid) {
		t.Errorf("a parameter: %v", err)
	}
}

func TestRoutesRefuseWithoutASession(t *testing.T) {
	mux := http.NewServeMux()
	newAPI(t).Register(mux)
	for _, route := range []struct{ method, path string }{
		{"GET", "/api/v1/winutil/catalog"},
		{"GET", "/api/v1/devices/" + uuid.NewString() + "/winutil"},
		{"POST", "/api/v1/devices/" + uuid.NewString() + "/winutil/runs"},
		{"POST", "/api/v1/devices/" + uuid.NewString() + "/winutil/apps"},
	} {
		w := httptest.NewRecorder()
		mux.ServeHTTP(w, httptest.NewRequest(route.method, route.path, strings.NewReader("{}")))
		if w.Code != http.StatusUnauthorized && w.Code != http.StatusForbidden {
			t.Errorf("%s %s: status %d without a session", route.method, route.path, w.Code)
		}
	}
}

func TestBadBodiesAreRefusedBeforeTheService(t *testing.T) {
	a := newAPI(t)
	id := uuid.NewString()
	for name, h := range map[string]func(http.ResponseWriter, *http.Request) error{"run": a.run, "apps": a.apps} {
		r := request(t, "POST", "/x", "{not json", rbac.RoleOrgAdmin, uuid.New())
		r.SetPathValue("id", id)
		if err := h(httptest.NewRecorder(), r); err == nil {
			t.Errorf("%s accepted a body that is not JSON", name)
		}
	}
	r := request(t, "POST", "/x", "{}", rbac.RoleOrgAdmin, uuid.New())
	r.SetPathValue("id", "not-a-uuid")
	if err := a.run(httptest.NewRecorder(), r); err == nil {
		t.Error("a device id that is not a UUID")
	}
	if err := a.state(httptest.NewRecorder(), r); err == nil {
		t.Error("a device id that is not a UUID")
	}
	if err := a.apps(httptest.NewRecorder(), r); err == nil {
		t.Error("a device id that is not a UUID")
	}
}
