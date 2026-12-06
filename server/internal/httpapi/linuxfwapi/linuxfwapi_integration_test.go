//go:build integration

package linuxfwapi

import (
	"bytes"
	"context"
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
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/linuxfw"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// resolver signs one user in as an organization admin; noStepUp makes the second-factor check refuse.
type resolver struct {
	user     *auth.User
	org      uuid.UUID
	noStepUp bool
}

func (r *resolver) CheckStepUp(*auth.Session) error {
	if r.noStepUp {
		return errors.New("not stepped up")
	}
	return nil
}

func (r *resolver) Authenticate(_ context.Context, token string) (*auth.Session, *auth.User, error) {
	if token != r.user.ID.String() {
		return nil, nil, auth.ErrInvalidSession
	}
	return &auth.Session{ID: uuid.New(), UserID: r.user.ID, State: auth.StateActive}, r.user, nil
}

func (r *resolver) LoadPrincipal(context.Context, uuid.UUID) (*rbac.Principal, error) {
	return rbac.NewPrincipal(r.user.ID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: r.org}})
}

type fixture struct {
	t       *testing.T
	ctx     context.Context
	db      *database.DB
	res     *resolver
	handler http.Handler
	device  uuid.UUID
	name    string
	token   string
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, sql, args...).Scan(&id)
	}); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, sql, args...).Scan(&n)
	}); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB, name: "HQ-1"}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	js := jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	svc := linuxfw.New(inst.DB, js, logger, log)
	svc.RegisterChanges(changes.New(inst.DB, js, logger, log))

	org := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	site := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	uid := f.id(`INSERT INTO users (email, display_name) VALUES ('admin@example.com', 'admin') RETURNING id`)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	f.device = f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'linux', $4, now(), now()) RETURNING id`, org, site, f.name, key)
	f.res = &resolver{user: &auth.User{ID: uid, Email: "admin@example.com", DisplayName: "admin"}, org: org}
	f.token = uid.String()

	sessions, err := httpapi.NewSessions(f.res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	New(svc, sessions).Register(mux)
	f.handler = sessions.Load(mux)
	return f
}

func (f *fixture) do(method, path, token string, body any) *httptest.ResponseRecorder {
	var rd io.Reader
	if body != nil {
		b, _ := json.Marshal(body)
		rd = bytes.NewReader(b)
	}
	req := httptest.NewRequest(method, path, rd)
	if token != "" {
		req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: token})
	}
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, req)
	return w
}

func (f *fixture) base() string { return "/api/v1/devices/" + f.device.String() + "/firewall/linux" }

func (f *fixture) jobs() int { return f.count(`SELECT count(*) FROM jobs`) }

var newRule = linuxfw.Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "8080"}

func TestRuleRoutesNeedSignIn(t *testing.T) {
	f := newFixture(t)
	for _, c := range []struct{ method, path string }{
		{"PUT", f.base() + "/rules/abc"},
		{"DELETE", f.base() + "/rules/abc"},
	} {
		if w := f.do(c.method, c.path, "", nil); w.Code != http.StatusUnauthorized {
			t.Errorf("anonymous %s: %d", c.method, w.Code)
		}
	}
	if n := f.jobs(); n != 0 {
		t.Fatalf("an anonymous call made %d jobs", n)
	}
}

func TestReplaceRule(t *testing.T) {
	f := newFixture(t)
	path := f.base() + "/rules/handle-5"

	// No second factor: refused before anything else, and no job.
	f.res.noStepUp = true
	w := f.do("PUT", path, f.token, map[string]any{"confirm": f.name, "rule": newRule})
	if w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Fatalf("replace without step-up: %d %s", w.Code, w.Body)
	}
	f.res.noStepUp = false

	// The computer's name must be typed.
	for _, confirm := range []string{"", "other-box"} {
		w = f.do("PUT", path, f.token, map[string]any{"confirm": confirm, "rule": newRule})
		if w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "confirm") {
			t.Fatalf("replace with confirm %q: %d %s", confirm, w.Code, w.Body)
		}
	}

	// A rule the form cannot make is refused with the field named.
	bad := newRule
	bad.Port = "99999"
	w = f.do("PUT", path, f.token, map[string]any{"confirm": f.name, "rule": bad})
	if w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "port") {
		t.Fatalf("replace with a bad port: %d %s", w.Code, w.Body)
	}
	if n := f.jobs(); n != 0 {
		t.Fatalf("refused calls made %d jobs", n)
	}

	// The name is matched without regard to case and spaces; the change is opened as a job.
	w = f.do("PUT", path, f.token, map[string]any{"confirm": " " + strings.ToLower(f.name) + " ", "opId": uuid.NewString(), "rule": newRule})
	if w.Code != http.StatusAccepted {
		t.Fatalf("replace: %d %s", w.Code, w.Body)
	}
	if n := f.jobs(); n != 1 {
		t.Fatalf("jobs after replace: %d", n)
	}
}

func TestRemoveRule(t *testing.T) {
	f := newFixture(t)
	path := f.base() + "/rules/handle-5"

	f.res.noStepUp = true
	w := f.do("DELETE", path+"?confirm="+f.name, f.token, nil)
	if w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Fatalf("remove without step-up: %d %s", w.Code, w.Body)
	}
	f.res.noStepUp = false

	// Removing without the computer's name typed is refused, as is the wrong name.
	for _, q := range []string{"", "?confirm=", "?confirm=other-box"} {
		w = f.do("DELETE", path+q, f.token, nil)
		if w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "confirm") {
			t.Fatalf("remove with %q: %d %s", q, w.Code, w.Body)
		}
	}
	if w = f.do("DELETE", path+"?confirm="+f.name+"&opId=nope", f.token, nil); w.Code != http.StatusUnprocessableEntity {
		t.Fatalf("remove with a bad opId: %d %s", w.Code, w.Body)
	}
	if n := f.jobs(); n != 0 {
		t.Fatalf("refused calls made %d jobs", n)
	}

	w = f.do("DELETE", path+"?confirm="+f.name+"&opId="+uuid.NewString(), f.token, nil)
	if w.Code != http.StatusAccepted {
		t.Fatalf("remove: %d %s", w.Code, w.Body)
	}
	if n := f.jobs(); n != 1 {
		t.Fatalf("jobs after remove: %d", n)
	}
}

func TestRuleRoutesUnknownDevice(t *testing.T) {
	f := newFixture(t)
	path := "/api/v1/devices/" + uuid.NewString() + "/firewall/linux/rules/handle-5"
	if w := f.do("DELETE", path+"?confirm="+f.name, f.token, nil); w.Code != http.StatusNotFound {
		t.Errorf("remove on an unknown device: %d %s", w.Code, w.Body)
	}
	if w := f.do("PUT", path, f.token, map[string]any{"confirm": f.name, "rule": newRule}); w.Code != http.StatusNotFound {
		t.Errorf("replace on an unknown device: %d %s", w.Code, w.Body)
	}
}

func TestReadsAnswerEmpty(t *testing.T) {
	f := newFixture(t)
	var rules struct {
		Backend  string   `json:"backend"`
		SSHPorts []string `json:"sshPorts"`
		Rules    []any    `json:"rules"`
	}
	w := f.do("GET", f.base()+"/rules", f.token, nil)
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &rules) != nil || rules.Backend != "unknown" || len(rules.Rules) != 0 {
		t.Fatalf("rules: %d %s", w.Code, w.Body)
	}
	// A computer that has not reported has no ports: the console offers no SSH entry rather than guessing 22.
	if !strings.Contains(w.Body.String(), `"sshPorts":[]`) {
		t.Fatalf("sshPorts should be an empty list: %s", w.Body)
	}
}
