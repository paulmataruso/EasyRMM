//go:build integration

package hypervapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/relay"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/rdpcreds"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// relayJobs records the jobs the relay starts. The relay starts one from its own goroutine too (relay_close for a session
// whose agent never attached), so the record is guarded.
type relayJobs struct {
	mu      sync.Mutex
	started []string
}

func (r *relayJobs) Start(_ context.Context, _ access.Caller, _ uuid.UUID, action string, params json.RawMessage) error {
	r.mu.Lock()
	defer r.mu.Unlock()
	r.started = append(r.started, action+" "+string(params))
	return nil
}

func (r *relayJobs) all() []string {
	r.mu.Lock()
	defer r.mu.Unlock()
	return append([]string(nil), r.started...)
}

type relayCreds struct{}

func (relayCreds) OpenForHyperv(context.Context, rdpcreds.HypervUse) (*rdpcreds.Opened, error) {
	return nil, errors.New("not used")
}

type noGuests struct{}

func (noGuests) LinkedGuest(context.Context, uuid.UUID, string) (uuid.UUID, bool, error) {
	return uuid.Nil, false, nil
}

type flagSetter struct{ got []bool }

func (f *flagSetter) SetAllowedForVMConsole(_ context.Context, _ access.Caller, _, _ uuid.UUID, allowed bool) error {
	f.got = append(f.got, allowed)
	return nil
}

// stableResolver signs one organization administrator in with one session, so a ticket bound to it works on the next request.
type stableResolver struct {
	user     *auth.User
	org      uuid.UUID
	session  uuid.UUID
	noStepUp bool
}

func (r *stableResolver) CheckStepUp(*auth.Session) error {
	if r.noStepUp {
		return errors.New("not stepped up")
	}
	return nil
}

func (r *stableResolver) Authenticate(_ context.Context, token string) (*auth.Session, *auth.User, error) {
	if token != r.user.ID.String() {
		return nil, nil, auth.ErrInvalidSession
	}
	return &auth.Session{ID: r.session, UserID: r.user.ID, State: auth.StateActive}, r.user, nil
}

func (r *stableResolver) LoadPrincipal(context.Context, uuid.UUID) (*rbac.Principal, error) {
	return rbac.NewPrincipal(r.user.ID, []rbac.Assignment{{Role: rbac.RoleOrgAdmin, OrganizationID: r.org}})
}

type relayFixture struct {
	t       *testing.T
	ctx     context.Context
	db      *database.DB
	res     *stableResolver
	handler http.Handler
	jobs    *relayJobs
	flag    *flagSetter
	host    uuid.UUID
	vm      string
	org     uuid.UUID
}

func (f *relayFixture) do(method, path, body string, hdr ...string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, bytes.NewBufferString(body))
	req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: f.res.user.ID.String()})
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	req.Header.Set("Content-Type", "application/json")
	for i := 0; i+1 < len(hdr); i += 2 {
		req.Header.Set(hdr[i], hdr[i+1])
	}
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, req)
	return w
}

func newRelayFixture(t *testing.T) *relayFixture {
	t.Helper()
	inst := testdb.New(t)
	f := &relayFixture{t: t, ctx: context.Background(), db: inst.DB, jobs: &relayJobs{}, flag: &flagSetter{}, vm: uuid.NewString()}
	id := func(sql string, args ...any) (out uuid.UUID) {
		if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&out) }); err != nil {
			t.Fatal(err)
		}
		return
	}
	f.org = id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	site := id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.org)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	f.host = id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_version, agent_accepts_build, agent_accepts)
		VALUES ($1, $2, 'HV-1', 'HV-1', 'windows', $3, now(), '1.0.0-rc.26', '1.0.0-rc.26', ARRAY[$4]::text[]) RETURNING id`, f.org, site, key, hvaccess.CapabilityRelay)
	inv, _ := json.Marshal(map[string]any{"total": 1, "vms": []map[string]any{{"id": f.vm, "name": "web-1", "state": "running"}}})
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), $2)`, f.host, inv)
		return err
	}); err != nil {
		t.Fatal(err)
	}
	uid := id(`INSERT INTO users (email, display_name) VALUES ('admin@example.com', 'admin') RETURNING id`)
	f.res = &stableResolver{user: &auth.User{ID: uid, Email: "admin@example.com", DisplayName: "admin"}, org: f.org, session: uuid.New()}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	svc, err := relay.New(inst.DB, audit.New(inst.DB, time.Now), f.jobs, relayCreds{}, noGuests{},
		relay.Config{Guacd: relay.Guacd{Addr: "127.0.0.1:1", Gateway: netip.MustParseAddr("127.0.0.1")},
			Caller: func(context.Context, uuid.UUID) (access.Caller, error) {
				return access.Caller{}, errors.New("not used")
			}}, log)
	if err != nil {
		t.Fatal(err)
	}
	sessions, err := httpapi.NewSessions(f.res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	NewRelay(svc, sessions, f.flag).Register(mux)
	f.handler = sessions.Load(mux)
	return f
}

func TestRelayRoutes(t *testing.T) {
	f := newRelayFixture(t)
	base := "/api/v1/hyperv/hosts/" + f.host.String()
	open := base + "/vms/" + f.vm + "/sessions"
	body := `{"kind":"console","credential":{"username":"hvadmin","password":"pw-for-the-test"},"size":{"width":1280,"height":720},"dpi":96}`

	// Not signed in; no step-up; a body that is not JSON; unknown fields; a bad VM.
	if w := httptest.NewRecorder(); true {
		req := httptest.NewRequest("POST", open, strings.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		f.handler.ServeHTTP(w, req)
		if w.Code != http.StatusUnauthorized {
			t.Errorf("anonymous: %d", w.Code)
		}
	}
	if w := f.do("POST", open, "nope", "Content-Type", "text/plain"); w.Code != http.StatusUnsupportedMediaType {
		t.Errorf("not JSON: %d", w.Code)
	}
	if w := f.do("POST", open, `{"kind":"console","bogus":1}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("unknown field: %d", w.Code)
	}
	if w := f.do("POST", base+"/vms/not-a-guid/sessions", body); w.Code != http.StatusUnprocessableEntity && w.Code != http.StatusBadRequest {
		t.Errorf("a bad VM ID: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", "/api/v1/hyperv/hosts/x/vms/"+f.vm+"/sessions", body); w.Code != http.StatusNotFound {
		t.Errorf("a bad host ID: %d", w.Code)
	}
	f.res.noStepUp = true
	if w := f.do("POST", open, body); w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Errorf("no step-up: %d %s", w.Code, w.Body)
	}
	if len(f.jobs.all()) != 0 {
		t.Error("a job started without step-up")
	}
	f.res.noStepUp = false

	// Open.
	w := f.do("POST", open, body)
	if w.Code != http.StatusCreated {
		t.Fatalf("open: %d %s", w.Code, w.Body)
	}
	var res struct {
		SessionID  uuid.UUID `json:"sessionId"`
		StreamPath string    `json:"streamPath"`
		Ticket     string    `json:"ticket"`
		EndsAt     time.Time `json:"endsAt"`
		TakesOver  []string  `json:"takesOver"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &res); err != nil || res.Ticket == "" || res.TakesOver == nil || !res.EndsAt.After(time.Now().Add(7*time.Hour)) ||
		res.StreamPath != strings.Replace(hvaccess.APIStreamPath, "{id}", res.SessionID.String(), 1) {
		t.Fatalf("answer %s %v", w.Body, err)
	}
	if started := f.jobs.all(); len(started) != 1 || !strings.HasPrefix(started[0], hvaccess.ActionRelayOpen) || strings.Contains(started[0], "pw-for-the-test") {
		t.Errorf("jobs %v", started)
	}
	if strings.Contains(w.Body.String(), "pw-for-the-test") {
		t.Error("the answer holds the password")
	}

	// The list shows it, as the caller's own.
	var list struct{ Items []relay.Session }
	if w := f.do("GET", base+"/sessions", ""); w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &list) != nil || len(list.Items) != 1 || !list.Items[0].Mine || list.Items[0].State != "pending" {
		t.Errorf("list %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/hyperv/hosts/"+uuid.NewString()+"/sessions", ""); w.Code != http.StatusNotFound {
		t.Errorf("another host: %d", w.Code)
	}

	// The stream: a wrong ticket and no ticket are not found; the right ticket without an Origin is refused.
	stream := "/api/v1/hyperv/relay/" + res.SessionID.String() + "/stream"
	for _, q := range []string{"", "?ticket=wrong"} {
		if w := f.do("GET", stream+q, ""); w.Code != http.StatusConflict && w.Code != http.StatusNotFound {
			t.Errorf("stream%s: %d", q, w.Code)
		}
	}
	if w := f.do("GET", "/api/v1/hyperv/relay/bad/stream?ticket=x", ""); w.Code != http.StatusNotFound {
		t.Errorf("a bad session ID: %d", w.Code)
	}
	if w := f.do("GET", stream+"?ticket="+res.Ticket, ""); w.Code != http.StatusForbidden {
		t.Errorf("a ticket with no origin: %d %s", w.Code, w.Body)
	}

	// End: the session is closed; asking again finds nothing. (The refused stream above ended the first one.)
	w = f.do("POST", open, body)
	if err := json.Unmarshal(w.Body.Bytes(), &res); err != nil || w.Code != http.StatusCreated {
		t.Fatalf("second open: %d %s", w.Code, w.Body)
	}
	del := base + "/sessions/" + res.SessionID.String()
	if w := f.do("DELETE", del, ""); w.Code != http.StatusNoContent {
		t.Errorf("end: %d %s", w.Code, w.Body)
	}
	if w := f.do("DELETE", del, ""); w.Code != http.StatusNotFound {
		t.Errorf("end again: %d", w.Code)
	}
	if w := f.do("DELETE", base+"/sessions/x", ""); w.Code != http.StatusNotFound {
		t.Errorf("end a bad ID: %d", w.Code)
	}
	if w := f.do("DELETE", "/api/v1/hyperv/hosts/x/sessions/"+res.SessionID.String(), ""); w.Code != http.StatusNotFound {
		t.Errorf("end on a bad host: %d", w.Code)
	}

	// The .rdp file.
	rdp := base + "/vms/" + f.vm + "/console.rdp?address=10.1.2.3"
	w = f.do("GET", rdp, "")
	if w.Code != http.StatusOK || w.Header().Get("Content-Type") != "application/x-rdp" || !strings.Contains(w.Header().Get("Content-Disposition"), `filename="web-1.rdp"`) ||
		!strings.Contains(w.Body.String(), "pcb:s:"+f.vm) || strings.Contains(strings.ToLower(w.Body.String()), "password") {
		t.Errorf("rdp: %d %v %s", w.Code, w.Header(), w.Body)
	}
	if w := f.do("GET", base+"/vms/"+f.vm+"/console.rdp?address=bad%20host", ""); w.Code != http.StatusUnprocessableEntity && w.Code != http.StatusBadRequest {
		t.Errorf("rdp bad address: %d", w.Code)
	}
	if w := f.do("GET", "/api/v1/hyperv/hosts/x/vms/"+f.vm+"/console.rdp?address=10.1.2.3", ""); w.Code != http.StatusNotFound {
		t.Errorf("rdp bad host: %d", w.Code)
	}
	f.res.noStepUp = true
	if w := f.do("GET", rdp, ""); w.Code != http.StatusUnauthorized {
		t.Errorf("rdp without step-up: %d", w.Code)
	}
	f.res.noStepUp = false

	// The console flag on a saved credential.
	flag := "/api/v1/devices/" + f.host.String() + "/rdp-credentials/" + uuid.NewString() + "/vm-console"
	if w := f.do("PUT", flag, `{"allowed":true}`); w.Code != http.StatusNoContent || len(f.flag.got) != 1 || !f.flag.got[0] {
		t.Errorf("flag: %d %v", w.Code, f.flag.got)
	}
	if w := f.do("PUT", "/api/v1/devices/x/rdp-credentials/"+uuid.NewString()+"/vm-console", `{"allowed":true}`); w.Code != http.StatusNotFound {
		t.Errorf("flag bad device: %d", w.Code)
	}
	if w := f.do("PUT", "/api/v1/devices/"+f.host.String()+"/rdp-credentials/x/vm-console", `{"allowed":true}`); w.Code != http.StatusNotFound {
		t.Errorf("flag bad credential: %d", w.Code)
	}
	if w := f.do("PUT", flag, `{"allowed":true,"x":1}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("flag body: %d", w.Code)
	}
	f.res.noStepUp = true
	if w := f.do("PUT", flag, `{"allowed":false}`); w.Code != http.StatusUnauthorized || len(f.flag.got) != 1 {
		t.Errorf("flag without step-up: %d", w.Code)
	}
	f.res.noStepUp = false

	// The platform's settings need settings.manage, which an organization administrator does not have.
	if w := f.do("GET", "/api/v1/hyperv/relay-settings", ""); w.Code != http.StatusForbidden {
		t.Errorf("settings: %d", w.Code)
	}
	if w := f.do("PUT", "/api/v1/hyperv/relay-settings", `{"idleMinutes":5,"maxHours":2,"bridgeRange":"46000-46100"}`); w.Code != http.StatusForbidden {
		t.Errorf("settings put: %d", w.Code)
	}
	if w := f.do("PUT", "/api/v1/hyperv/relay-settings", `{"idleMinutes":5,"zzz":1}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("settings body: %d", w.Code)
	}
	f.res.noStepUp = true
	if w := f.do("PUT", "/api/v1/hyperv/relay-settings", `{}`); w.Code != http.StatusUnauthorized {
		t.Errorf("settings no step-up: %d", w.Code)
	}
	f.res.noStepUp = false

	// The organization's clipboard choice.
	org := "/api/v1/organizations/" + f.org.String() + "/hyperv/access-settings"
	var cl struct {
		On bool `json:"guestRdpClipboard"`
	}
	if w := f.do("GET", org, ""); w.Code != http.StatusOK || json.Unmarshal(w.Body.Bytes(), &cl) != nil || cl.On {
		t.Errorf("clipboard default: %d %s", w.Code, w.Body)
	}
	if w := f.do("PUT", org, `{"guestRdpClipboard":true}`); w.Code != http.StatusOK {
		t.Errorf("clipboard put: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", org, ""); json.Unmarshal(w.Body.Bytes(), &cl) != nil || !cl.On {
		t.Errorf("clipboard on: %s", w.Body)
	}
	if w := f.do("GET", "/api/v1/organizations/"+uuid.NewString()+"/hyperv/access-settings", ""); w.Code != http.StatusNotFound {
		t.Errorf("another organization: %d", w.Code)
	}
	for _, p := range []string{"/api/v1/organizations/x/hyperv/access-settings"} {
		if w := f.do("GET", p, ""); w.Code != http.StatusNotFound {
			t.Errorf("%s: %d", p, w.Code)
		}
		if w := f.do("PUT", p, `{}`); w.Code != http.StatusNotFound {
			t.Errorf("put %s: %d", p, w.Code)
		}
	}
	if w := f.do("PUT", org, `{"junk":1}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("clipboard body: %d", w.Code)
	}
	f.res.noStepUp = true
	if w := f.do("PUT", org, `{"guestRdpClipboard":false}`); w.Code != http.StatusUnauthorized {
		t.Errorf("clipboard no step-up: %d", w.Code)
	}
}
