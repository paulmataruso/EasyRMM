//go:build integration

package changesapi

import (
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

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

const testKind = jobs.KindLinuxFirewall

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
	jobs    *jobs.Service
	svc     *changes.Service
	res     *resolver
	caller  access.Caller
	handler http.Handler
	device  uuid.UUID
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

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.svc = changes.New(inst.DB, f.jobs, logger, log)
	f.jobs.RegisterNative(testKind, func(context.Context, pgx.Tx, jobs.NativeResult) error { return nil })
	f.svc.RegisterModule(changes.Module{
		Name: "linux_ssh", Perm: rbac.PermDeviceHarden,
		Keep:   func(c changes.Change) jobs.NativeJob { return nativeJob("keep", c.ID) },
		Revert: func(c changes.Change) jobs.NativeJob { return nativeJob("revert", c.ID) },
		Status: func(c changes.Change) jobs.NativeJob { return nativeJob("status", c.ID) },
	})

	org := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	site := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	uid := f.id(`INSERT INTO users (email, display_name) VALUES ('admin@example.com', 'admin') RETURNING id`)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	f.device = f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, 'HQ-1', 'HQ-1', 'linux', $3, now(), now()) RETURNING id`, org, site, key)
	f.res = &resolver{user: &auth.User{ID: uid, Email: "admin@example.com", DisplayName: "admin"}, org: org}
	p, err := f.res.LoadPrincipal(f.ctx, uid)
	if err != nil {
		t.Fatal(err)
	}
	f.caller = access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: uid, Label: "admin@example.com"})

	sessions, err := httpapi.NewSessions(f.res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	New(f.svc, sessions).Register(mux)
	f.handler = sessions.Load(mux)
	return f
}

func nativeJob(verb string, op uuid.UUID) jobs.NativeJob {
	return jobs.NativeJob{
		Kind: testKind, Name: "change " + verb, Shell: agentproto.ShellBash, Body: "true", Args: []string{verb, op.String()},
		Timeout: 60, Payload: json.RawMessage(`{"opId":"` + op.String() + `","verb":"` + verb + `"}`),
		Perm: rbac.PermDeviceHarden, Verb: "change this computer", Platform: "linux", AuditAction: "device.change.test",
	}
}

// open arms a change on the computer, as an apply job does.
func (f *fixture) open() uuid.UUID {
	f.t.Helper()
	op := uuid.New()
	in := nativeJob("apply", op)
	in.Change = &jobs.ChangeRef{OpID: op, Module: "linux_ssh", WindowSeconds: 600, SpecSha: "sha-1", Spec: json.RawMessage(`{"a":1}`)}
	if _, err := f.jobs.CreateNativeJob(f.ctx, f.caller, f.device, in); err != nil {
		f.t.Fatal(err)
	}
	return op
}

func (f *fixture) do(method, path, token string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, nil)
	if token != "" {
		req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: token})
	}
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, req)
	return w
}

func (f *fixture) base() string { return "/api/v1/devices/" + f.device.String() + "/changes" }

type answerBody struct {
	Change *changes.Change `json:"change"`
	Job    *jobs.Job       `json:"job"`
}

func TestListNeedsSignIn(t *testing.T) {
	f := newFixture(t)
	if w := f.do("GET", f.base(), ""); w.Code != http.StatusUnauthorized {
		t.Fatalf("anonymous list: %d", w.Code)
	}
}

func TestList(t *testing.T) {
	f := newFixture(t)
	token := f.res.user.ID.String()
	var empty struct{ Changes []changes.Change }
	w := f.do("GET", f.base(), token)
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &empty) != nil || len(empty.Changes) != 0 {
		t.Fatalf("empty: %d %s", w.Code, w.Body)
	}
	op := f.open()
	var got struct{ Changes []changes.Change }
	w = f.do("GET", f.base(), token)
	if w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil || len(got.Changes) != 1 ||
		got.Changes[0].ID != op || !got.Changes[0].Open {
		t.Fatalf("list: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/devices/not-an-id/changes", token); w.Code != http.StatusNotFound {
		t.Errorf("bad device id should be 404: %d", w.Code)
	}
}

func TestKeep(t *testing.T) {
	f := newFixture(t)
	token := f.res.user.ID.String()
	op := f.open()
	// Keeping needs no second factor: the person's sign-in is what the change put at risk.
	f.res.noStepUp = true
	var got answerBody
	w := f.do("POST", f.base()+"/"+op.String()+"/keep", token)
	if w.Code != http.StatusAccepted || json.Unmarshal(w.Body.Bytes(), &got) != nil || got.Job == nil || got.Change == nil || got.Change.ID != op {
		t.Fatalf("keep: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", f.base()+"/not-an-id/keep", token); w.Code != http.StatusNotFound {
		t.Errorf("bad op id: %d", w.Code)
	}
	if w := f.do("POST", f.base()+"/"+uuid.NewString()+"/keep", token); w.Code != http.StatusNotFound {
		t.Errorf("unknown change: %d", w.Code)
	}
	if w := f.do("POST", f.base()+"/"+op.String()+"/keep", ""); w.Code != http.StatusUnauthorized {
		t.Errorf("anonymous keep: %d", w.Code)
	}
}

func TestRevertNeedsStepUp(t *testing.T) {
	f := newFixture(t)
	token := f.res.user.ID.String()
	op := f.open()
	path := f.base() + "/" + op.String() + "/revert"

	f.res.noStepUp = true
	w := f.do("POST", path, token)
	if w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Fatalf("revert without step-up: %d %s", w.Code, w.Body)
	}
	ch, err := f.svc.Get(f.ctx, f.caller, f.device, op)
	if err != nil || ch.Status != changes.StatusArmed || ch.Open != true {
		t.Fatalf("a refused revert changed the change: %v %+v", err, ch)
	}

	f.res.noStepUp = false
	var got answerBody
	w = f.do("POST", path, token)
	if w.Code != http.StatusAccepted || json.Unmarshal(w.Body.Bytes(), &got) != nil || got.Job == nil {
		t.Fatalf("revert with step-up: %d %s", w.Code, w.Body)
	}
}
