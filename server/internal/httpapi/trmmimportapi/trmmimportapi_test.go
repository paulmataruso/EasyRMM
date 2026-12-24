package trmmimportapi

import (
	"bytes"
	"context"
	"errors"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/trmmimport"
)

const testKey = "FAKEKEY0123456789ABCDEFGHIJKLMNO" //nolint:gosec // a test key

// fakeService records what the routes passed.
type fakeService struct {
	mu    sync.Mutex
	calls []string
	keys  []string
	fail  error
}

func (f *fakeService) note(name, k string) error {
	f.mu.Lock()
	defer f.mu.Unlock()
	f.calls = append(f.calls, name)
	f.keys = append(f.keys, k)
	return f.fail
}

func (f *fakeService) Connect(_ context.Context, _ access.Caller, in trmmimport.ConnectInput, k string) (*trmmimport.Connected, error) {
	return &trmmimport.Connected{Import: &trmmimport.Import{Address: in.Address}}, f.note("connect", k)
}

func (f *fakeService) ListImports(context.Context, access.Caller) ([]*trmmimport.Import, error) {
	return []*trmmimport.Import{}, f.note("list", "")
}

func (f *fakeService) GetProgress(context.Context, access.Caller, uuid.UUID) (*trmmimport.Progress, error) {
	return &trmmimport.Progress{}, f.note("progress", "")
}

func (f *fakeService) Visible(_ context.Context, _ access.Caller, _ uuid.UUID, k string) (*trmmimport.Visible, error) {
	return &trmmimport.Visible{}, f.note("visible", k)
}

func (f *fakeService) SiteComputers(_ context.Context, _ access.Caller, _ uuid.UUID, site int64, k string) ([]trmmimport.SiteComputer, error) {
	return []trmmimport.SiteComputer{{AgentID: "a1"}}, f.note("computers "+strconv.FormatInt(site, 10), k)
}

func (f *fakeService) ChooseSites(_ context.Context, _ access.Caller, _ uuid.UUID, in trmmimport.SiteChoice, k string) (*trmmimport.Import, error) {
	if len(in.SiteIDs) != 2 || len(in.Computers["13"]) != 1 {
		return nil, errors.New("sites and computers not passed")
	}
	return &trmmimport.Import{}, f.note("sites", k)
}

func (f *fakeService) Preview(_ context.Context, _ access.Caller, _ uuid.UUID, in trmmimport.PlanInput, k string) (*trmmimport.Plan, error) {
	return &trmmimport.Plan{}, f.note("preview "+in.Timezones["11"]+" "+in.Organizations["1"]+" "+in.Sites["11"], k)
}

func (f *fakeService) Import(_ context.Context, _ access.Caller, _ uuid.UUID, in trmmimport.PlanInput, k string) (*trmmimport.Plan, error) {
	return &trmmimport.Plan{Applied: true}, f.note("import "+in.Organizations["1"]+" "+in.Sites["11"], k)
}

func (f *fakeService) MoveConfirmation(_ context.Context, _ access.Caller, _ uuid.UUID, ids []uuid.UUID) (*trmmimport.Confirmation, error) {
	return &trmmimport.Confirmation{Computers: len(ids)}, f.note("confirmation", "")
}

func (f *fakeService) StartMove(_ context.Context, _ access.Caller, _ uuid.UUID, in trmmimport.MoveInput, k string) (*trmmimport.Run, error) {
	return &trmmimport.Run{State: "running"}, f.note("move "+in.Confirm, k)
}

func (f *fakeService) GetRun(context.Context, access.Caller, uuid.UUID, uuid.UUID) (*trmmimport.Run, error) {
	return &trmmimport.Run{}, f.note("run", "")
}

func (f *fakeService) StopMove(context.Context, access.Caller, uuid.UUID, uuid.UUID) (*trmmimport.Run, error) {
	return &trmmimport.Run{}, f.note("stop", "")
}

func (f *fakeService) ConfirmLink(context.Context, access.Caller, uuid.UUID, uuid.UUID, uuid.UUID) (*trmmimport.ProgressComputer, error) {
	return &trmmimport.ProgressComputer{}, f.note("link", "")
}

func (f *fakeService) RefreshPatchPolicies(_ context.Context, _ access.Caller, _ uuid.UUID, k string) (*trmmimport.Progress, error) {
	return &trmmimport.Progress{}, f.note("patch", k)
}

// resolver signs in two people: a super administrator and a technician.
type resolver struct {
	users    map[uuid.UUID]*auth.User
	tech     uuid.UUID
	noStepUp bool
}

func (r *resolver) CheckStepUp(*auth.Session) error {
	if r.noStepUp {
		return errors.New("not stepped up")
	}
	return nil
}

func (r *resolver) Authenticate(_ context.Context, token string) (*auth.Session, *auth.User, error) {
	id, err := uuid.Parse(token)
	if err != nil || r.users[id] == nil {
		return nil, nil, auth.ErrInvalidSession
	}
	return &auth.Session{ID: uuid.New(), UserID: id, State: auth.StateActive}, r.users[id], nil
}

func (r *resolver) LoadPrincipal(_ context.Context, id uuid.UUID) (*rbac.Principal, error) {
	a := rbac.Assignment{Role: rbac.RoleSuperAdmin}
	if id == r.tech {
		a = rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: uuid.New()}
	}
	return rbac.NewPrincipal(id, []rbac.Assignment{a})
}

func TestRoutes(t *testing.T) {
	adminID, techID := uuid.New(), uuid.New()
	res := &resolver{tech: techID, users: map[uuid.UUID]*auth.User{
		adminID: {ID: adminID, Email: "root@example.com"}, techID: {ID: techID, Email: "admin@example.com"},
	}}
	s, err := httpapi.NewSessions(res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	svc := &fakeService{}
	mux := http.NewServeMux()
	New(svc, s).Register(mux)
	var logs bytes.Buffer
	h := httpapi.RequestContext(slog.New(slog.NewTextHandler(&logs, &slog.HandlerOptions{Level: slog.LevelDebug})))(s.Load(mux))
	do := func(method, path, token, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: token})
		req.Header.Set(KeyHeader, testKey)
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		w := httptest.NewRecorder()
		h.ServeHTTP(w, req)
		return w
	}
	id, run, comp := uuid.New(), uuid.New(), uuid.New()
	base := "/api/v1/trmm-imports"
	routes := []struct {
		method, path, body, call string
		status                   int
		stepUp, key              bool
	}{
		{"POST", base + "/connect", `{"address":"https://api.example.com"}`, "connect", 201, true, true},
		{"GET", base, "", "list", 200, false, false},
		{"GET", base + "/" + id.String(), "", "progress", 200, false, false},
		{"GET", base + "/" + id.String() + "/visible", "", "visible", 200, false, true},
		{"PUT", base + "/" + id.String() + "/sites", `{"siteIds":[11,12],"computers":{"13":["a1"]}}`, "sites", 200, false, true},
		{"GET", base + "/" + id.String() + "/sites/13/computers", "", "computers 13", 200, false, true},
		{"POST", base + "/" + id.String() + "/preview", `{"timezones":{"11":"Europe/London"},"organizations":{"1":"org-id"},"sites":{"11":"site-id"}}`, "preview Europe/London org-id site-id", 200, false, true},
		{"POST", base + "/" + id.String() + "/import", `{"organizations":{"1":"org-id"},"sites":{"11":"site-id"}}`, "import org-id site-id", 200, false, true},
		{"POST", base + "/" + id.String() + "/moves/confirmation", `{"computerIds":["` + comp.String() + `"]}`, "confirmation", 200, false, false},
		{"POST", base + "/" + id.String() + "/moves", `{"computerIds":["` + comp.String() + `"],"confirm":"Install"}`, "move Install", 202, true, true},
		{"GET", base + "/" + id.String() + "/moves/" + run.String(), "", "run", 200, false, false},
		{"POST", base + "/" + id.String() + "/moves/" + run.String() + "/stop", "", "stop", 200, false, false},
		{"POST", base + "/" + id.String() + "/computers/" + comp.String() + "/link", `{"deviceId":"` + uuid.New().String() + `"}`, "link", 200, false, false},
		{"POST", base + "/" + id.String() + "/patch-policies", "", "patch", 200, false, true},
	}
	for _, r := range routes {
		// Nobody signed in; an organization administrator.
		if w := do(r.method, r.path, "", r.body); w.Code != http.StatusUnauthorized {
			t.Errorf("%s %s signed out: %d", r.method, r.path, w.Code)
		}
		if w := do(r.method, r.path, techID.String(), r.body); w.Code != http.StatusForbidden {
			t.Errorf("%s %s by an organization administrator: %d", r.method, r.path, w.Code)
		}
		res.noStepUp = true
		w := do(r.method, r.path, adminID.String(), r.body)
		if r.stepUp && (w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required")) {
			t.Errorf("%s %s without step-up: %d %s", r.method, r.path, w.Code, w.Body)
		}
		if !r.stepUp && w.Code != r.status {
			t.Errorf("%s %s needs no step-up: %d %s", r.method, r.path, w.Code, w.Body)
		}
		res.noStepUp = false
		svc.calls, svc.keys = nil, nil
		w = do(r.method, r.path, adminID.String(), r.body)
		if w.Code != r.status || len(svc.calls) != 1 || svc.calls[0] != r.call {
			t.Errorf("%s %s: %d %s, calls %q", r.method, r.path, w.Code, w.Body, svc.calls)
			continue
		}
		if r.key && svc.keys[0] != testKey {
			t.Errorf("%s %s did not pass the key", r.method, r.path)
		}
		if strings.Contains(w.Body.String(), testKey) {
			t.Errorf("%s %s answered the key", r.method, r.path)
		}
	}
	// Bad input. The bodies are strict: a field that is none is refused.
	for _, p := range []string{"/preview", "/import"} {
		if w := do("POST", base+"/"+id.String()+p, adminID.String(), `{"orgs":{}}`); w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "not a recognized field") {
			t.Errorf("an unknown field to %s: %d %s", p, w.Code, w.Body)
		}
	}
	if w := do("POST", base+"/"+id.String()+"/computers/"+comp.String()+"/link", adminID.String(), `{}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a link without a device: %d", w.Code)
	}
	if w := do("POST", base+"/connect", adminID.String(), `{"address":"x","key":"`+testKey+`"}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a key in the body: %d %s", w.Code, w.Body)
	}
	if w := do("GET", base+"/not-an-id", adminID.String(), ""); w.Code != http.StatusNotFound {
		t.Errorf("a malformed ID: %d", w.Code)
	}
	if w := do("GET", base+"/"+id.String()+"/sites/x/computers", adminID.String(), ""); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a site ID that is none: %d", w.Code)
	}
	for _, p := range []string{"/visible", "/sites/13/computers", "/sites", "/preview", "/import", "/moves/confirmation", "/moves", "/patch-policies"} {
		method := "POST"
		switch p {
		case "/visible", "/sites/13/computers":
			method = "GET"
		case "/sites":
			method = "PUT"
		}
		if w := do(method, base+"/not-an-id"+p, adminID.String(), `{}`); w.Code != http.StatusNotFound {
			t.Errorf("%s with a malformed ID: %d", p, w.Code)
		}
	}
	for _, p := range []string{"/moves/x", "/moves/x/stop", "/computers/x/link"} {
		method := "POST"
		if p == "/moves/x" {
			method = "GET"
		}
		if w := do(method, base+"/"+id.String()+p, adminID.String(), `{"deviceId":"`+uuid.New().String()+`"}`); w.Code != http.StatusNotFound {
			t.Errorf("%s with a malformed ID: %d", p, w.Code)
		}
	}
	for _, r := range routes {
		if r.body == "" {
			continue
		}
		if w := do(r.method, r.path, adminID.String(), `{"nope":1}`); w.Code != http.StatusUnprocessableEntity {
			t.Errorf("%s %s with an unknown field: %d", r.method, r.path, w.Code)
		}
	}
	// A failure of the service: its error, never the key, and nothing logged with it.
	svc.fail = errors.New("database is down")
	for _, r := range routes {
		svc.calls = nil
		if w := do(r.method, r.path, adminID.String(), r.body); w.Code != http.StatusInternalServerError || strings.Contains(w.Body.String(), testKey) {
			t.Errorf("%s %s failing: %d", r.method, r.path, w.Code)
		}
	}
	svc.fail = apperr.Invalid("key", "TacticalRMM refused this key.")
	if w := do("POST", base+"/connect", adminID.String(), `{"address":"https://api.example.com"}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a refused key: %d", w.Code)
	}
	if strings.Contains(logs.String(), testKey) {
		t.Error("the key was logged")
	}
	if !strings.Contains(logs.String(), "/api/v1/trmm-imports") {
		t.Error("the requests were not logged at all: the check above proves nothing")
	}
}
