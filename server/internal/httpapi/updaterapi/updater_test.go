package updaterapi

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

type resolver struct {
	users map[uuid.UUID]*auth.User
	// noStepUp makes the step-up check refuse.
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
	api              *API
	handler          http.Handler
	admin, tech      string
	audit            *auditor
	res              *resolver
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
	f.res = res
	f.api = New(f.status, f.requests, "v1.2.3", f.audit, s)
	f.api.Register(mux)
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

// install writes what the updater would: a status that can be asked, and a
// list of releases.
func (f *fixture) install(t *testing.T, status string, rel string) {
	t.Helper()
	if status != "" {
		if err := os.WriteFile(filepath.Join(f.status, "status.json"), []byte(status), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	if rel != "" {
		if err := os.WriteFile(filepath.Join(f.status, "releases.json"), []byte(rel), 0o600); err != nil {
			t.Fatal(err)
		}
	}
}

const (
	idleStatus = `{"running":"v1.2.3","channel":"stable","updated":"2026-11-28T10:00:00Z",
	 "attempt":{"id":"a","action":"upgrade","step":"finished","result":"succeeded","started":"2026-11-28T09:00:00Z"},
	 "rollback":{"to":"v1.2.2","since":"2026-11-28T09:00:00Z","until":"2099-01-01T00:00:00Z"}}`
	releaseList = `{"checked":"2026-11-28T10:00:00Z","channel":"stable","running":"v1.2.3","releases":[
	 {"version":"v1.4.0","kind":"release","relation":"newer","verified":false,"problem":"bad"},
	 {"version":"v1.3.0","kind":"release","relation":"newer","verified":true,"commit":"abc","notes":"Notes."},
	 {"version":"v1.2.3","kind":"release","relation":"running","verified":true},
	 {"version":"v1.2.2","kind":"release","relation":"older","verified":true}]}`
)

func TestRequests(t *testing.T) {
	for _, c := range []struct{ action, body, version string }{
		{"upgrade", `{"action":"upgrade","version":"v1.3.0"}`, "v1.3.0"},
		{"rollback", `{"action":"rollback"}`, ""},
	} {
		f := newFixture(t, true)
		f.install(t, idleStatus, releaseList)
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

// A check changes nothing: no step-up, no audit record, and it works while
// the page could not ask for anything else.
func TestCheckRequest(t *testing.T) {
	f := newFixture(t, true)
	f.res.noStepUp = true
	if w := f.do("POST", "/api/v1/updater/request", f.admin, `{"action":"check"}`); w.Code != 202 {
		t.Fatalf("%d %s", w.Code, w.Body)
	}
	if len(f.audit.events) != 0 {
		t.Errorf("audit: %+v", f.audit.events)
	}
	if entries, _ := os.ReadDir(f.requests); len(entries) != 1 {
		t.Errorf("files: %v", entries)
	}
}

func TestRequestNeedsStepUp(t *testing.T) {
	f := newFixture(t, true)
	f.install(t, idleStatus, releaseList)
	f.res.noStepUp = true
	for _, body := range []string{`{"action":"upgrade","version":"v1.3.0"}`, `{"action":"rollback"}`} {
		w := f.do("POST", "/api/v1/updater/request", f.admin, body)
		if w.Code != 401 || !strings.Contains(w.Body.String(), "step_up_required") {
			t.Errorf("%s: %d %s", body, w.Code, w.Body)
		}
	}
	if entries, _ := os.ReadDir(f.requests); len(entries) != 0 || len(f.audit.events) != 0 {
		t.Error("a request without a step-up wrote something")
	}
}

func TestRequestRefused(t *testing.T) {
	f := newFixture(t, true)
	for _, body := range []string{`{"action":"reboot"}`, `{}`, `nope`, `{"action":"upgrade","version":"../x"}`,
		`{"action":"upgrade"}`, `{"action":"rollback","version":"v1.3.0"}`} {
		if w := f.do("POST", "/api/v1/updater/request", f.admin, body); w.Code != 400 {
			t.Errorf("%s: %d", body, w.Code)
		}
	}
	if entries, _ := os.ReadDir(f.requests); len(entries) != 0 || len(f.audit.events) != 0 {
		t.Error("a refused request wrote something")
	}
}

// What the page would not have offered is refused at once, with its reason.
func TestRequestAdmission(t *testing.T) {
	up := func(v string) string { return `{"action":"upgrade","version":"` + v + `"}` }
	for name, c := range map[string]struct{ status, rel, body, code string }{
		"no status":     {"", releaseList, up("v1.3.0"), "updater_not_installed"},
		"running":       {strings.Replace(idleStatus, `"succeeded"`, `"running"`, 1), releaseList, up("v1.3.0"), "updater_busy"},
		"no list":       {idleStatus, "", up("v1.3.0"), "updater_no_releases"},
		"not listed":    {idleStatus, releaseList, up("v9.0.0"), "updater_unknown_version"},
		"not verified":  {idleStatus, releaseList, up("v1.4.0"), "updater_unverified"},
		"running one":   {idleStatus, releaseList, up("v1.2.3"), "updater_not_newer"},
		"older":         {idleStatus, releaseList, up("v1.2.2"), "updater_not_newer"},
		"no rollback":   {strings.Replace(idleStatus, "2099", "2001", 1), releaseList, `{"action":"rollback"}`, "updater_no_rollback"},
		"none at all":   {`{"running":"v1.2.3"}`, releaseList, `{"action":"rollback"}`, "updater_no_rollback"},
		"already asked": {idleStatus, releaseList, up("v1.3.0"), "updater_request_waiting"},
	} {
		f := newFixture(t, true)
		f.install(t, c.status, c.rel)
		if name == "already asked" {
			doc := `{"id":"x","action":"upgrade","version":"v1.3.0","by":"a","state":"waiting","at":"` + time.Now().Format(time.RFC3339) + `"}`
			if err := os.WriteFile(filepath.Join(f.status, "request.json"), []byte(doc), 0o600); err != nil {
				t.Fatal(err)
			}
		}
		w := f.do("POST", "/api/v1/updater/request", f.admin, c.body)
		if w.Code != 409 || !strings.Contains(w.Body.String(), c.code) {
			t.Errorf("%s: %d %s", name, w.Code, w.Body)
		}
		if entries, _ := os.ReadDir(f.requests); len(entries) != 0 || len(f.audit.events) != 0 {
			t.Errorf("%s: a refused request wrote something", name)
		}
	}
	// A hold refuses too; a waiting report that is old does not.
	f := newFixture(t, true)
	f.install(t, idleStatus, releaseList)
	if err := os.WriteFile(filepath.Join(f.status, "hold"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	if w := f.do("POST", "/api/v1/updater/request", f.admin, up("v1.3.0")); w.Code != 409 || !strings.Contains(w.Body.String(), "updater_held") {
		t.Errorf("held: %d %s", w.Code, w.Body)
	}
	_ = os.Remove(filepath.Join(f.status, "hold"))
	old := `{"id":"x","action":"upgrade","state":"waiting","at":"2020-01-01T00:00:00Z"}`
	if err := os.WriteFile(filepath.Join(f.status, "request.json"), []byte(old), 0o600); err != nil {
		t.Fatal(err)
	}
	if w := f.do("POST", "/api/v1/updater/request", f.admin, up("v1.3.0")); w.Code != 202 {
		t.Errorf("an old waiting report blocked: %d %s", w.Code, w.Body)
	}
}

func TestStatusShowsRequestAndReleases(t *testing.T) {
	f := newFixture(t, true)
	f.install(t, idleStatus, releaseList)
	doc := `{"id":"x","action":"upgrade","version":"v1.3.0","by":"a","state":"refused","reason":"nope","at":"2026-11-28T10:00:00Z"}`
	if err := os.WriteFile(filepath.Join(f.status, "request.json"), []byte(doc), 0o600); err != nil {
		t.Fatal(err)
	}
	var got Response
	if err := json.Unmarshal(f.do("GET", "/api/v1/updater/status", f.admin, "").Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.Request == nil || got.Request.State != "refused" || got.Request.Reason != "nope" ||
		got.Releases == nil || len(got.Releases.Releases) != 4 || got.Releases.Releases[1].Notes != "Notes." || !got.Releases.Releases[1].Verified {
		t.Fatalf("%+v", got)
	}
	// A corrupt file shows nothing, and an empty list is a list.
	f.install(t, "", `{"checked":"2026-11-28T10:00:00Z","error":"no network"}`)
	if err := os.WriteFile(filepath.Join(f.status, "request.json"), []byte("{"), 0o600); err != nil {
		t.Fatal(err)
	}
	got = Response{}
	if err := json.Unmarshal(f.do("GET", "/api/v1/updater/status", f.admin, "").Body.Bytes(), &got); err != nil {
		t.Fatal(err)
	}
	if got.Request != nil || got.Releases == nil || got.Releases.Releases == nil || got.Releases.Error != "no network" {
		t.Fatalf("%+v", got)
	}
}

func TestRequestsNotConfigured(t *testing.T) {
	f := newFixture(t, false)
	w := f.do("POST", "/api/v1/updater/request", f.admin, `{"action":"check"}`)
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
	if w := f.do("POST", "/api/v1/updater/request", f.admin, `{"action":"check"}`); w.Code != 404 {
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

func i64(v int64) *int64 { return &v }

func TestGuardsBlockWhatStrandsAgents(t *testing.T) {
	backup := Guards{JobKey: i64(5), Move: i64(0), Authority: i64(0)}
	for name, c := range map[string]struct {
		backup, live Guards
		want         int
	}{
		"nothing changed":        {backup, Guards{JobKey: i64(5), Move: i64(0), Authority: i64(0)}, 0},
		"a floor below":          {backup, Guards{JobKey: i64(4), Move: i64(0), Authority: i64(0)}, 0},
		"a newer job key":        {backup, Guards{JobKey: i64(6), Move: i64(0), Authority: i64(0)}, 1},
		"a name move":            {backup, Guards{JobKey: i64(5), Move: i64(9), Authority: i64(0)}, 1},
		"a new authority":        {backup, Guards{JobKey: i64(5), Move: i64(0), Authority: i64(7)}, 1},
		"all three":              {backup, Guards{JobKey: i64(6), Move: i64(9), Authority: i64(7)}, 3},
		"no record, baseline":    {Guards{}, Guards{JobKey: i64(1), Move: i64(0), Authority: i64(0)}, 0},
		"no record, a rotation":  {Guards{}, Guards{JobKey: i64(2), Move: i64(0), Authority: i64(0)}, 1},
		"live cannot be read":    {backup, Guards{JobKey: i64(5), Move: i64(0)}, 1},
		"unknown and a new name": {Guards{JobKey: i64(1)}, Guards{JobKey: i64(1), Move: i64(3), Authority: i64(0)}, 1},
	} {
		if got := c.backup.Blocked(c.live); len(got) != c.want {
			t.Errorf("%s: %d reasons %v, want %d", name, len(got), got, c.want)
		}
	}
}

// A rollback across a key, name or authority change is refused at once, as the
// host refuses it without --strand-agents, and the page shows why.
func TestRollbackIsRefusedWhenAgentsMovedSinceTheBackup(t *testing.T) {
	status := strings.Replace(idleStatus, `"until":"2099-01-01T00:00:00Z"`,
		`"until":"2099-01-01T00:00:00Z","guards":{"jobKeyGeneration":5,"moveGeneration":0,"authorityGeneration":0}`, 1)
	for name, c := range map[string]struct {
		live    Guards
		liveErr error
		code    string
	}{
		"nothing moved":   {Guards{JobKey: i64(5), Move: i64(0), Authority: i64(0)}, nil, ""},
		"a newer key":     {Guards{JobKey: i64(6), Move: i64(0), Authority: i64(0)}, nil, "updater_rollback_strands_agents"},
		"a name move":     {Guards{JobKey: i64(5), Move: i64(8), Authority: i64(0)}, nil, "updater_rollback_strands_agents"},
		"an authority":    {Guards{JobKey: i64(5), Move: i64(0), Authority: i64(8)}, nil, "updater_rollback_strands_agents"},
		"unreadable live": {Guards{}, errors.New("db down"), "updater_rollback_strands_agents"},
	} {
		f := newFixture(t, true)
		f.install(t, status, releaseList)
		live, liveErr := c.live, c.liveErr
		f.api.WithGuards(func(context.Context) (Guards, error) { return live, liveErr })
		w := f.do("POST", "/api/v1/updater/request", f.admin, `{"action":"rollback"}`)
		if c.code == "" {
			if w.Code != 202 {
				t.Errorf("%s: %d %s", name, w.Code, w.Body)
			}
		} else {
			if w.Code != 409 || !strings.Contains(w.Body.String(), c.code) || !strings.Contains(w.Body.String(), "--strand-agents") {
				t.Errorf("%s: %d %s", name, w.Code, w.Body)
			}
			if entries, _ := os.ReadDir(f.requests); len(entries) != 0 {
				t.Errorf("%s: a refused rollback wrote a request", name)
			}
		}
		s := f.do("GET", "/api/v1/updater/status", f.admin, "")
		var got Response
		if err := json.Unmarshal(s.Body.Bytes(), &got); err != nil || got.Rollback == nil || (len(got.Rollback.Blocked) > 0) != (c.code != "") {
			t.Errorf("%s: the page shows %+v (%v)", name, got.Rollback, err)
		}
	}
	// A backup from before the guards records nothing: unknown, and a changed
	// ring blocks.
	f := newFixture(t, true)
	f.install(t, idleStatus, releaseList)
	f.api.WithGuards(func(context.Context) (Guards, error) {
		return Guards{JobKey: i64(3), Move: i64(0), Authority: i64(0)}, nil
	})
	if w := f.do("POST", "/api/v1/updater/request", f.admin, `{"action":"rollback"}`); w.Code != 409 {
		t.Errorf("no record: %d %s", w.Code, w.Body)
	}
}
