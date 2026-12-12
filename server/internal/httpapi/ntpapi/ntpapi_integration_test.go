//go:build integration

package ntpapi

import (
	"bytes"
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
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
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/ntpfleet"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

type resolver struct {
	user *auth.User
	org  uuid.UUID
}

func (r *resolver) CheckStepUp(*auth.Session) error { return nil }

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
	t        *testing.T
	ctx      context.Context
	db       *database.DB
	handler  http.Handler
	token    string
	org      uuid.UUID
	site     uuid.UUID
	linux    uuid.UUID
	windows  uuid.UUID
	outsider uuid.UUID
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	js := jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	svc := ntpfleet.New(inst.DB, logger, js, log)

	f.org = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.org)
	other := f.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	otherSite := f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, other)
	uid := f.id(`INSERT INTO users (email, display_name) VALUES ('admin@example.com', 'admin') RETURNING id`)
	dev := func(org, site uuid.UUID, name, platform string) uuid.UUID {
		key := make([]byte, 32)
		_, _ = rand.Read(key)
		return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at, agent_online_until)
			VALUES ($1, $2, $3, $3, $4, $5, now(), now(), now() + interval '1 hour') RETURNING id`, org, site, name, platform, key)
	}
	f.linux, f.windows, f.outsider = dev(f.org, f.site, "lin-1", "linux"), dev(f.org, f.site, "WIN-1", "windows"), dev(other, otherSite, "OUT", "linux")
	res := &resolver{user: &auth.User{ID: uid, Email: "admin@example.com", DisplayName: "admin"}, org: f.org}
	f.token = uid.String()
	sessions, err := httpapi.NewSessions(res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	New(svc).Register(mux)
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

func decode[T any](t *testing.T, w *httptest.ResponseRecorder) T {
	t.Helper()
	var v T
	if err := json.Unmarshal(w.Body.Bytes(), &v); err != nil {
		t.Fatalf("%v: %s", err, w.Body)
	}
	return v
}

func TestRoutesNeedSignIn(t *testing.T) {
	f := newFixture(t)
	id := f.linux.String()
	for _, c := range []struct{ method, path string }{
		{"GET", "/api/v1/ntp/policies?organizationId=" + f.org.String()},
		{"POST", "/api/v1/ntp/policies"},
		{"PATCH", "/api/v1/ntp/policies/" + id},
		{"DELETE", "/api/v1/ntp/policies/" + id},
		{"GET", "/api/v1/ntp/fleet?organizationId=" + f.org.String()},
		{"POST", "/api/v1/ntp/apply"},
		{"POST", "/api/v1/ntp/read"},
		{"GET", "/api/v1/devices/" + id + "/time"},
		{"POST", "/api/v1/devices/" + id + "/time/read"},
		{"POST", "/api/v1/devices/" + id + "/time/linux"},
	} {
		if w := f.do(c.method, c.path, "", nil); w.Code != http.StatusUnauthorized {
			t.Errorf("anonymous %s %s: %d", c.method, c.path, w.Code)
		}
	}
	if n := f.count(`SELECT count(*) FROM ntp_policies`) + f.count(`SELECT count(*) FROM jobs`); n != 0 {
		t.Errorf("an anonymous call changed %d rows", n)
	}
}

func TestPolicyRoutes(t *testing.T) {
	f := newFixture(t)
	w := f.do("POST", "/api/v1/ntp/policies", f.token, map[string]any{"scope": "organization", "targetId": f.org, "ntpServers": "time.example", "linuxTimezone": "UTC"})
	if w.Code != http.StatusCreated {
		t.Fatalf("create: %d %s", w.Code, w.Body)
	}
	p := decode[ntpfleet.Policy](t, w)
	if p.NTPServers != "time.example" || p.Scope != "organization" || !p.CanEdit {
		t.Fatalf("%+v", p)
	}
	if w := f.do("POST", "/api/v1/ntp/policies", f.token, map[string]any{"scope": "organization", "targetId": f.org, "ntpServers": "other.example"}); w.Code != http.StatusConflict {
		t.Errorf("a second one: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", "/api/v1/ntp/policies", f.token, map[string]any{"scope": "site", "targetId": f.site, "ntpServers": "a;b"}); w.Code != http.StatusUnprocessableEntity || !strings.Contains(w.Body.String(), "ntpServers") {
		t.Errorf("a bad server: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", "/api/v1/ntp/policies", f.token, "not an object"); w.Code != http.StatusBadRequest && w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a bad body: %d", w.Code)
	}
	w = f.do("GET", "/api/v1/ntp/policies?organizationId="+f.org.String(), f.token, nil)
	if got := decode[struct{ Items []ntpfleet.Policy }](t, w); w.Code != http.StatusOK || len(got.Items) != 1 {
		t.Fatalf("list: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/ntp/policies", f.token, nil); w.Code != http.StatusUnprocessableEntity && w.Code != http.StatusBadRequest && w.Code != http.StatusNotFound {
		t.Errorf("list without an organization: %d", w.Code)
	}
	w = f.do("PATCH", "/api/v1/ntp/policies/"+p.ID.String(), f.token, map[string]any{"ntpServers": "changed.example", "enabled": false})
	if got := decode[ntpfleet.Policy](t, w); w.Code != http.StatusOK || got.NTPServers != "changed.example" || got.Enabled {
		t.Fatalf("patch: %d %s", w.Code, w.Body)
	}
	if w := f.do("PATCH", "/api/v1/ntp/policies/not-an-id", f.token, map[string]any{"ntpServers": "x.example"}); w.Code == http.StatusOK {
		t.Errorf("a bad id: %d", w.Code)
	}
	if w := f.do("DELETE", "/api/v1/ntp/policies/"+p.ID.String(), f.token, nil); w.Code != http.StatusNoContent {
		t.Fatalf("delete: %d %s", w.Code, w.Body)
	}
	if w := f.do("DELETE", "/api/v1/ntp/policies/"+p.ID.String(), f.token, nil); w.Code != http.StatusNotFound {
		t.Errorf("delete again: %d", w.Code)
	}
}

func TestFleetApplyReadAndDeviceRoutes(t *testing.T) {
	f := newFixture(t)
	f.do("POST", "/api/v1/ntp/policies", f.token, map[string]any{"scope": "organization", "targetId": f.org, "ntpServers": "time.example", "linuxTimezone": "Europe/Berlin"})

	w := f.do("GET", "/api/v1/ntp/fleet?organizationId="+f.org.String(), f.token, nil)
	fl := decode[ntpfleet.Fleet](t, w)
	if w.Code != http.StatusOK || len(fl.Devices) != 2 || fl.Counts["unknown"] != 2 {
		t.Fatalf("fleet: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/ntp/fleet?organizationId=nope", f.token, nil); w.Code == http.StatusOK {
		t.Errorf("a bad scope: %d", w.Code)
	}
	if w := f.do("GET", "/api/v1/ntp/fleet?siteId="+f.site.String(), f.token, nil); w.Code != http.StatusOK {
		t.Errorf("by site: %d", w.Code)
	}

	// The Linux computer has no state: apply starts a read of it. The job is a real linux_ntp job.
	w = f.do("POST", "/api/v1/ntp/apply", f.token, map[string]any{"deviceId": f.linux})
	if r := decode[ntpfleet.Result](t, w); w.Code != http.StatusAccepted || r.Started != 1 {
		t.Fatalf("apply: %d %s", w.Code, w.Body)
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE kind = 'linux_ntp'`); n != 1 {
		t.Fatalf("%d linux_ntp jobs", n)
	}
	if w := f.do("POST", "/api/v1/ntp/apply", f.token, map[string]any{}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("apply with no scope: %d %s", w.Code, w.Body)
	}
	w = f.do("POST", "/api/v1/ntp/read", f.token, map[string]any{"organizationId": f.org})
	// The Windows computer's read is refused here: this server has no module catalog. The Linux one's is started.
	if r := decode[ntpfleet.Result](t, w); w.Code != http.StatusAccepted || r.Started != 1 || r.Skipped["refused"] != 1 {
		t.Fatalf("read: %d %s", w.Code, w.Body)
	}

	dev := "/api/v1/devices/" + f.linux.String()
	w = f.do("GET", dev+"/time", f.token, nil)
	if d := decode[ntpfleet.DeviceTime](t, w); w.Code != http.StatusOK || d.Platform != "linux" || d.PolicyServers != "time.example" || d.PolicyTimezone != "Europe/Berlin" {
		t.Fatalf("device: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/devices/"+f.outsider.String()+"/time", f.token, nil); w.Code != http.StatusNotFound {
		t.Errorf("another organization's device: %d", w.Code)
	}
	if w := f.do("POST", dev+"/time/read", f.token, nil); w.Code != http.StatusAccepted {
		t.Errorf("read: %d %s", w.Code, w.Body)
	}
	before := f.count(`SELECT count(*) FROM jobs`)
	if w := f.do("POST", dev+"/time/linux", f.token, map[string]any{"ntpServers": "a;b"}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a bad server: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", dev+"/time/linux", f.token, "no"); w.Code == http.StatusAccepted {
		t.Errorf("a bad body: %d", w.Code)
	}
	if f.count(`SELECT count(*) FROM jobs`) != before {
		t.Error("a refused call made a job")
	}
	if w := f.do("POST", dev+"/time/linux", f.token, map[string]any{"ntpServers": "a.example", "timezone": "Europe/Berlin"}); w.Code != http.StatusAccepted {
		t.Errorf("set: %d %s", w.Code, w.Body)
	}
	if f.count(`SELECT count(*) FROM jobs`) != before+1 {
		t.Error("the set made no job")
	}
	// A Windows computer is not a Linux one.
	if w := f.do("POST", "/api/v1/devices/"+f.windows.String()+"/time/linux", f.token, map[string]any{"ntpServers": "a.example"}); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("set on Windows: %d", w.Code)
	}
	if w := f.do("POST", "/api/v1/devices/"+f.windows.String()+"/time/read", f.token, nil); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("read on Windows: %d", w.Code)
	}
	for _, p := range []string{"/time", "/time/read"} {
		if w := f.do("GET", "/api/v1/devices/bad-id"+p, f.token, nil); w.Code == http.StatusOK || w.Code == http.StatusAccepted {
			t.Errorf("a bad id on %s: %d", p, w.Code)
		}
	}
}
