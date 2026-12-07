//go:build integration

package hypervapi

import (
	"bytes"
	"context"
	"crypto/rand"
	"encoding/json"
	"io"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/httpapi"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/agentinstall"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// installJobs records what the install starts and answers a green preflight for the run it made.
type installJobs struct {
	mu      sync.Mutex
	started []string
	results map[uuid.UUID]agentinstall.RunResult
	vm      string
}

func (j *installJobs) Run(_ context.Context, _ access.Caller, device uuid.UUID, action string, params json.RawMessage, confirm string) (uuid.UUID, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	run := uuid.New()
	j.started = append(j.started, action+" "+confirm+" "+string(params))
	if action == "hyperv.vm_agent_preflight" || action == "hyperv.vm_agent_ssh_preflight" {
		os := "windows"
		if action == "hyperv.vm_agent_ssh_preflight" {
			os = "linux"
		}
		at := time.Now()
		data, _ := json.Marshal(map[string]any{"ok": true, "step": "checked", "vmId": j.vm, "os": os})
		j.results[run] = agentinstall.RunResult{Device: device, Action: action, Done: true, OK: true, FinishedAt: &at, Data: data}
	}
	return run, nil
}

func (j *installJobs) Result(_ context.Context, _ access.Caller, run uuid.UUID) (agentinstall.RunResult, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if r, ok := j.results[run]; ok {
		return r, nil
	}
	return agentinstall.RunResult{}, apperr.NotFound()
}

func (j *installJobs) all() []string {
	j.mu.Lock()
	defer j.mu.Unlock()
	return append([]string(nil), j.started...)
}

type installFixture struct {
	t       *testing.T
	ctx     context.Context
	db      *database.DB
	res     *stableResolver
	handler http.Handler
	jobs    *installJobs
	host    uuid.UUID
	site    uuid.UUID
	org     uuid.UUID
	vm      string
}

func (f *installFixture) do(method, path, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, bytes.NewBufferString(body))
	req.AddCookie(&http.Cookie{Name: "__Host-easyrmm_session", Value: f.res.user.ID.String()})
	req.Header.Set("Sec-Fetch-Site", "same-origin")
	req.Header.Set("Content-Type", "application/json")
	w := httptest.NewRecorder()
	f.handler.ServeHTTP(w, req)
	return w
}

func newInstallFixture(t *testing.T) *installFixture {
	t.Helper()
	inst := testdb.New(t)
	f := &installFixture{t: t, ctx: context.Background(), db: inst.DB, vm: uuid.NewString()}
	f.jobs = &installJobs{results: map[uuid.UUID]agentinstall.RunResult{}, vm: f.vm}
	id := func(sql string, args ...any) (out uuid.UUID) {
		if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&out) }); err != nil {
			t.Fatal(err)
		}
		return
	}
	f.org = id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site = id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.org)
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	f.host = id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, 'HV-1', 'HV-1', 'windows', $3, now(), now()) RETURNING id`, f.org, f.site, key)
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
	al := audit.New(inst.DB, time.Now)
	svc, err := agentinstall.New(inst.DB, al, f.jobs, agents.New(inst.DB, al, nil, log), log)
	if err != nil {
		t.Fatal(err)
	}
	svc.SetAddresses(func() []agentinstall.Address { return []agentinstall.Address{{URL: "https://rmm.example.test"}} })
	sessions, err := httpapi.NewSessions(f.res, []byte("0123456789abcdef0123456789abcdef"), nil, true)
	if err != nil {
		t.Fatal(err)
	}
	mux := http.NewServeMux()
	NewInstall(svc, sessions).Register(mux)
	f.handler = sessions.Load(mux)
	return f
}

func TestInstallRoutes(t *testing.T) {
	f := newInstallFixture(t)
	base := "/api/v1/hyperv/hosts/" + f.host.String() + "/vms/" + f.vm + "/agent-install"
	const password = "pw-for-the-test-ZZZ"
	account := `"guestUser":".\\hvtest","guestPassword":"` + password + `"`

	// Anonymous callers are refused, and a bad ID is not found.
	if w := httptest.NewRecorder(); true {
		f.handler.ServeHTTP(w, httptest.NewRequest("GET", base, nil))
		if w.Code != http.StatusUnauthorized {
			t.Errorf("anonymous: %d", w.Code)
		}
	}
	if w := f.do("GET", "/api/v1/hyperv/hosts/x/vms/"+f.vm+"/agent-install", ""); w.Code != http.StatusNotFound {
		t.Errorf("a bad host ID: %d", w.Code)
	}

	// Options: the sites, the addresses, nothing in the way; never cached.
	w := f.do("GET", base, "")
	if w.Code != http.StatusOK || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("options: %d %v", w.Code, w.Header())
	}
	var o agentinstall.Options
	if err := json.Unmarshal(w.Body.Bytes(), &o); err != nil || o.VMName != "web-1" || len(o.Sites) != 1 || len(o.Addresses) != 1 || o.Blocked != "" {
		t.Fatalf("%v %+v", err, o)
	}

	// Probe: a run to follow, and no credential in it.
	w = f.do("POST", base+"/probe", `{}`)
	if w.Code != http.StatusAccepted || !strings.Contains(w.Body.String(), `"runId"`) {
		t.Fatalf("probe: %d %s", w.Code, w.Body)
	}

	// Check: the account goes to the job; the answer holds only the run.
	w = f.do("POST", base+"/check", `{"serverUrl":"https://rmm.example.test",`+account+`}`)
	if w.Code != http.StatusAccepted || strings.Contains(w.Body.String(), password) {
		t.Fatalf("check: %d %s", w.Code, w.Body)
	}
	var run struct {
		RunID uuid.UUID `json:"runId"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &run); err != nil || run.RunID == uuid.Nil {
		t.Fatal(err)
	}
	// An address of the caller's own choosing, and an unknown field, are refused.
	if w := f.do("POST", base+"/check", `{"serverUrl":"https://evil.example",`+account+`}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a foreign address: %d", w.Code)
	}
	if w := f.do("POST", base+"/check", `{"serverUrl":"https://rmm.example.test","bogus":1,`+account+`}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("unknown field: %d", w.Code)
	}

	// Install without a step-up is refused before anything is read or made.
	body := `{"checkRunId":"` + run.RunID.String() + `","siteId":"` + f.site.String() + `","serverUrl":"https://rmm.example.test",` + account + `,"confirm":"install:web-1"}`
	f.res.noStepUp = true
	if w := f.do("POST", base, body); w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Errorf("no step-up: %d %s", w.Code, w.Body)
	}
	before := len(f.jobs.all())
	f.res.noStepUp = false
	if n := countRows(t, f, `SELECT count(*) FROM hyperv_agent_installs`); n != 0 || before != 2 {
		t.Fatalf("something was made without a step-up: %d rows, %d jobs", n, before)
	}

	// A wrong confirmation is a field error; then the real install.
	if w := f.do("POST", base, strings.Replace(body, "install:web-1", "install:nope", 1)); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a wrong confirmation: %d", w.Code)
	}
	w = f.do("POST", base, body)
	if w.Code != http.StatusCreated || strings.Contains(w.Body.String(), password) || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("install: %d %s", w.Code, w.Body)
	}
	var x agentinstall.Install
	if err := json.Unmarshal(w.Body.Bytes(), &x); err != nil || x.State != "starting" || x.VMName != "web-1" || !x.Open {
		t.Fatalf("%v %+v", err, x)
	}
	// The job carries the typed confirmation; the install row carries no secret.
	jobs := f.jobs.all()
	if len(jobs) != 3 || !strings.HasPrefix(jobs[2], "hyperv.vm_agent_install_start hyperv.vm_agent_install_start:web-1 ") {
		t.Fatalf("jobs: %v", jobs)
	}
	if dump := textOf(t, f, `SELECT coalesce(string_agg(t::text, ' '), '') FROM hyperv_agent_installs t`); strings.Contains(dump, password) {
		t.Error("the password is in the install row")
	}
	// The same again: one open install per VM.
	if w := f.do("POST", base, body); w.Code != http.StatusConflict || !strings.Contains(w.Body.String(), "already_running") {
		t.Errorf("a second install: %d %s", w.Code, w.Body)
	}

	// Read it, then cancel it.
	if w := f.do("GET", "/api/v1/hyperv/agent-installs/"+x.ID.String(), ""); w.Code != http.StatusOK || !strings.Contains(w.Body.String(), x.ID.String()) {
		t.Errorf("get: %d %s", w.Code, w.Body)
	}
	if w := f.do("GET", "/api/v1/hyperv/agent-installs/"+uuid.NewString(), ""); w.Code != http.StatusNotFound {
		t.Errorf("an unknown install: %d", w.Code)
	}
	if w := f.do("GET", "/api/v1/hyperv/agent-installs/nope", ""); w.Code != http.StatusNotFound && w.Code != http.StatusBadRequest {
		t.Errorf("a bad install ID: %d", w.Code)
	}
	w = f.do("POST", "/api/v1/hyperv/agent-installs/"+x.ID.String()+"/cancel", `{}`)
	if w.Code != http.StatusOK || !strings.Contains(w.Body.String(), `"canceled"`) {
		t.Fatalf("cancel: %d %s", w.Code, w.Body)
	}

	// Clean up: step-up, the confirmation, the account again; the answer is a run to follow and never the password.
	clean := `{` + account + `,"confirm":"cleanup:web-1"}`
	f.res.noStepUp = true
	if w := f.do("POST", "/api/v1/hyperv/agent-installs/"+x.ID.String()+"/cleanup", clean); w.Code != http.StatusUnauthorized {
		t.Errorf("clean-up without step-up: %d", w.Code)
	}
	f.res.noStepUp = false
	w = f.do("POST", "/api/v1/hyperv/agent-installs/"+x.ID.String()+"/cleanup", clean)
	if w.Code != http.StatusAccepted || strings.Contains(w.Body.String(), password) {
		t.Fatalf("clean-up: %d %s", w.Code, w.Body)
	}
	if w := f.do("POST", "/api/v1/hyperv/agent-installs/"+x.ID.String()+"/cleanup", `{`+account+`,"bogus":1}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("clean-up with an unknown field: %d", w.Code)
	}
}

func countRows(t *testing.T, f *installFixture, sql string) int {
	t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql).Scan(&n) }); err != nil {
		t.Fatal(err)
	}
	return n
}

func textOf(t *testing.T, f *installFixture, sql string) string {
	t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql).Scan(&s) }); err != nil {
		t.Fatal(err)
	}
	return s
}

// A Linux machine goes through the same routes: the SSH probe takes no credential, the check and the install carry the secrets to the host's
// native actions and never into an answer or a row, a clean-up uses the install's own address and key, and an unknown field is refused.
func TestInstallRoutesLinux(t *testing.T) {
	f := newInstallFixture(t)
	base := "/api/v1/hyperv/hosts/" + f.host.String() + "/vms/" + f.vm + "/agent-install"
	const (
		login = "login-secret-ZZZ"
		sudo  = "sudo-secret-ZZZ"
		pass  = "phrase-secret-ZZZ"
		key   = "TElOVVgtS0VZLVNFQ1JFVC1aWlo="
		fp    = "SHA256:AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/AbCdE"
	)
	linux := `"os":"linux","sshAddress":"10.77.0.12","sshHostKey":"` + fp + `","guestUser":"hvtest","guestPassword":"` + login + `","sshPrivateKey":"` + key +
		`","sshKeyPassphrase":"` + pass + `","sudoPassword":"` + sudo + `"`
	secrets := []string{login, sudo, pass, key}
	noneIn := func(what, text string) {
		t.Helper()
		for _, s := range secrets {
			if strings.Contains(text, s) {
				t.Errorf("a secret is in %s", what)
			}
		}
	}

	w := f.do("POST", base+"/ssh-probe", `{"sshAddress":"10.77.0.12","sshPort":22}`)
	if w.Code != http.StatusAccepted || !strings.Contains(w.Body.String(), `"runId"`) || w.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("ssh probe: %d %s", w.Code, w.Body)
	}
	for name, body := range map[string]string{
		"a name":       `{"sshAddress":"guest.example.com"}`,
		"unknown":      `{"sshAddress":"10.77.0.12","bogus":1}`,
		"the console":  `{"sshAddress":"10.77.0.12","sshPort":2179}`,
		"no address":   `{}`,
		"a credential": `{"sshAddress":"10.77.0.12","guestPassword":"x"}`,
	} {
		if w := f.do("POST", base+"/ssh-probe", body); w.Code != http.StatusUnprocessableEntity {
			t.Errorf("%s: %d", name, w.Code)
		}
	}

	w = f.do("POST", base+"/check", `{"serverUrl":"https://rmm.example.test",`+linux+`}`)
	noneIn("the check's answer", w.Body.String())
	if w.Code != http.StatusAccepted {
		t.Fatalf("check: %d %s", w.Code, w.Body)
	}
	var run struct {
		RunID uuid.UUID `json:"runId"`
	}
	if err := json.Unmarshal(w.Body.Bytes(), &run); err != nil || run.RunID == uuid.Nil {
		t.Fatal(err)
	}
	if w := f.do("POST", base+"/check", `{"serverUrl":"https://rmm.example.test","os":"linux","guestUser":"u","guestPassword":"p"}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("a Linux check with no way in: %d", w.Code)
	}
	jobs := f.jobs.all()
	if len(jobs) < 2 || !strings.HasPrefix(jobs[1], "hyperv.vm_agent_ssh_preflight") {
		t.Fatalf("jobs: %v", jobs)
	}

	body := `{"checkRunId":"` + run.RunID.String() + `","siteId":"` + f.site.String() + `","serverUrl":"https://rmm.example.test",` + linux + `,"confirm":"install:web-1"}`
	f.res.noStepUp = true
	w = f.do("POST", base, body)
	noneIn("the refusal", w.Body.String())
	if w.Code != http.StatusUnauthorized || !strings.Contains(w.Body.String(), "step_up_required") {
		t.Errorf("no step-up: %d %s", w.Code, w.Body)
	}
	f.res.noStepUp = false
	w = f.do("POST", base, body)
	noneIn("the install's answer", w.Body.String())
	if w.Code != http.StatusCreated {
		t.Fatalf("install: %d %s", w.Code, w.Body)
	}
	var x agentinstall.Install
	if err := json.Unmarshal(w.Body.Bytes(), &x); err != nil || x.OS != "linux" || x.Address != "10.77.0.12" || !x.Open {
		t.Fatalf("%v %+v", err, x)
	}
	jobs = f.jobs.all()
	if last := jobs[len(jobs)-1]; !strings.HasPrefix(last, "hyperv.vm_agent_install_ssh_start hyperv.vm_agent_install_ssh_start:web-1 ") {
		t.Fatalf("the start: %s", last)
	}
	noneIn("the install row", textOf(t, f, `SELECT coalesce(string_agg(t::text, ' '), '') FROM hyperv_agent_installs t`))
	noneIn("the audit log", textOf(t, f, `SELECT coalesce(string_agg(t::text, ' '), '') FROM audit_log t`))

	// Cancel it, and clean up: the install's own address and key, whatever the request says; unknown fields are refused.
	if w := f.do("POST", "/api/v1/hyperv/agent-installs/"+x.ID.String()+"/cancel", `{}`); w.Code != http.StatusOK {
		t.Fatalf("cancel: %d", w.Code)
	}
	clean := `{"guestUser":"hvtest","guestPassword":"` + login + `","sudoPassword":"` + sudo + `","confirm":"cleanup:web-1"}`
	w = f.do("POST", "/api/v1/hyperv/agent-installs/"+x.ID.String()+"/cleanup", clean)
	noneIn("the clean-up's answer", w.Body.String())
	if w.Code != http.StatusAccepted {
		t.Fatalf("clean-up: %d %s", w.Code, w.Body)
	}
	jobs = f.jobs.all()
	last := jobs[len(jobs)-1]
	if !strings.HasPrefix(last, "hyperv.vm_agent_ssh_cleanup hyperv.vm_agent_ssh_cleanup:web-1 ") || !strings.Contains(last, `"sshAddress":"10.77.0.12"`) || !strings.Contains(last, fp) {
		t.Errorf("the clean-up: %s", last)
	}
	if w := f.do("POST", "/api/v1/hyperv/agent-installs/"+x.ID.String()+"/cleanup", `{"guestUser":"u","guestPassword":"p","bogus":1}`); w.Code != http.StatusUnprocessableEntity {
		t.Errorf("clean-up with an unknown field: %d", w.Code)
	}
}
