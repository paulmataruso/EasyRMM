//go:build integration

package hypervapi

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
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// resolver signs one user in as an administrator of one organization; noStepUp makes the second-factor check refuse.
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
	other   uuid.UUID // a computer of another organization
	site    uuid.UUID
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

func (f *fixture) computer(org, site uuid.UUID, name string) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now()) RETURNING id`, org, site, name, key)
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	jb := jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	hv := hyperv.New(inst.DB, logger, nil, nil, log)

	org := f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, org)
	org2 := f.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	site2 := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Far') RETURNING id`, org2)
	uid := f.id(`INSERT INTO users (email, display_name) VALUES ('admin@example.com', 'admin') RETURNING id`)
	f.device = f.computer(org, f.site, "HV-1")
	f.other = f.computer(org2, site2, "HV-2")
	f.res = &resolver{user: &auth.User{ID: uid, Email: "admin@example.com", DisplayName: "admin"}, org: org}

	sessions, err := httpapi.NewSessions(f.res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	New(hv, jb, sessions).Register(mux)
	f.handler = sessions.Load(mux)
	return f
}

// operation records an open operation of a computer, as the gate does.
func (f *fixture) operation(device uuid.UUID, state string) uuid.UUID {
	f.t.Helper()
	var org, site uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT organization_id, site_id FROM devices WHERE id = $1`, device).Scan(&org, &site)
	}); err != nil {
		f.t.Fatal(err)
	}
	op := uuid.New()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, vm_id, vm_name, host_name, state, settled_at)
			VALUES ($1, $2, $3, $4, 'write', 'hyperv.vm_create', $5, 'guest-1', 'HV-1', $6, CASE WHEN $6 IN ('running', 'sent') THEN NULL ELSE now() END)`,
			op, org, site, device, uuid.NewString(), state)
		return err
	}); err != nil {
		f.t.Fatal(err)
	}
	return op
}

func (f *fixture) do(method, path, token, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, bytes.NewBufferString(body))
	if token != "" {
		req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: token})
	}
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, req)
	return w
}

func (f *fixture) token() string { return f.res.user.ID.String() }

func TestListNeedsSignInAndHidesOtherOrganizations(t *testing.T) {
	f := newFixture(t)
	path := "/api/v1/devices/" + f.device.String() + "/hyperv/operations"
	if w := f.do("GET", path, "", ""); w.Code != http.StatusUnauthorized {
		t.Fatalf("anonymous: %d", w.Code)
	}
	var empty struct{ Items []json.RawMessage }
	if w := f.do("GET", path, f.token(), ""); w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &empty) != nil || empty.Items == nil || len(empty.Items) != 0 {
		t.Fatalf("empty list: %d %s", w.Code, w.Body)
	}
	op := f.operation(f.device, "running")
	var got struct {
		Items []struct {
			ID    uuid.UUID `json:"id"`
			State string    `json:"state"`
		}
	}
	if w := f.do("GET", path, f.token(), ""); w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &got) != nil || len(got.Items) != 1 || got.Items[0].ID != op {
		t.Fatalf("list: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/devices/"+f.other.String()+"/hyperv/operations", f.token(), ""); w.Code != http.StatusNotFound {
		t.Errorf("another organization's computer: %d", w.Code)
	}
	if w := f.do("GET", "/api/v1/devices/not-an-id/hyperv/operations", f.token(), ""); w.Code != http.StatusNotFound {
		t.Errorf("bad id: %d", w.Code)
	}
}

func TestGetOneOperation(t *testing.T) {
	f := newFixture(t)
	op := f.operation(f.device, "running")
	foreign := f.operation(f.other, "running")
	if w := f.do("GET", "/api/v1/hyperv/operations/"+op.String(), f.token(), ""); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), op.String()) {
		t.Fatalf("get: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/hyperv/operations/"+foreign.String(), f.token(), ""); w.Code != http.StatusNotFound {
		t.Errorf("another organization's operation: %d", w.Code)
	}
	if w := f.do("GET", "/api/v1/hyperv/operations/"+uuid.NewString(), f.token(), ""); w.Code != http.StatusNotFound {
		t.Errorf("unknown: %d", w.Code)
	}
	if w := f.do("GET", "/api/v1/hyperv/operations/"+op.String(), "", ""); w.Code != http.StatusUnauthorized {
		t.Errorf("anonymous: %d", w.Code)
	}
}

func TestCloseOfflineRefusals(t *testing.T) {
	f := newFixture(t)
	op := f.operation(f.device, "running")
	foreign := f.operation(f.other, "running")
	path := "/api/v1/hyperv/operations/" + op.String() + "/close-offline"
	good := `{"confirm":"hyperv.op_close:guest-1","epoch":1}`

	if w := f.do("POST", path, "", good); w.Code != http.StatusUnauthorized {
		t.Errorf("anonymous: %d", w.Code)
	}
	if w := f.do("POST", "/api/v1/hyperv/operations/"+foreign.String()+"/close-offline", f.token(), good); w.Code != http.StatusNotFound {
		t.Errorf("another organization's operation: %d", w.Code)
	}
	if w := f.do("POST", path, f.token(), `{"confirm":"yes","epoch":1}`); w.Code != http.StatusUnprocessableEntity && w.Code != http.StatusBadRequest {
		t.Errorf("wrong confirmation: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", path, f.token(), `{"confirm":"hyperv.op_close:guest-1","epoch":9}`); w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), "stale_request") {
		t.Errorf("stale epoch: %d %s", w.Code, w.Body)
	}
	f.res.noStepUp = true
	if w := f.do("POST", path, f.token(), good); w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Fatalf("no step-up: %d %s", w.Code, w.Body)
	}
	var open bool
	_ = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT settled_at IS NULL FROM hyperv_operations WHERE id = $1`, op).Scan(&open)
	})
	if !open {
		t.Fatal("a refused close settled the operation")
	}

	f.res.noStepUp = false
	var rec struct {
		State string `json:"state"`
	}
	if w := f.do("POST", path, f.token(), good); w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &rec) != nil || rec.State != "abandoned" {
		t.Fatalf("close: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", path, f.token(), good); w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), "not_closable") {
		t.Errorf("close twice: %d %s", w.Code, w.Body)
	}
}

func TestRunNowRefusals(t *testing.T) {
	f := newFixture(t)
	if w := f.do("POST", "/api/v1/hyperv/held-runs/"+uuid.NewString()+"/run-now", "", ""); w.Code != http.StatusUnauthorized {
		t.Errorf("anonymous: %d", w.Code)
	}
	if w := f.do("POST", "/api/v1/hyperv/held-runs/"+uuid.NewString()+"/run-now", f.token(), ""); w.Code != http.StatusNotFound {
		t.Errorf("a run that is not held: %d", w.Code)
	}
	if w := f.do("POST", "/api/v1/hyperv/held-runs/not-an-id/run-now", f.token(), ""); w.Code != http.StatusNotFound {
		t.Errorf("bad id: %d", w.Code)
	}
}
