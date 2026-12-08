//go:build integration

package agentinstall

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"net/netip"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/agents"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/hyperv/blockers"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

const (
	secretPassword = "Tr0ub4dor&3-SECRET-PASSWORD"
	serverURL      = "https://rmm.example.test"
)

// fakeJobs stands in for the jobs service: it records what the install starts and answers the results a test sets.
type fakeJobs struct {
	mu      sync.Mutex
	calls   []call
	failing map[string]error
	results map[uuid.UUID]RunResult
}

type call struct {
	device  uuid.UUID
	action  string
	params  map[string]any
	confirm string
	system  bool
	run     uuid.UUID
}

func (j *fakeJobs) Run(_ context.Context, c access.Caller, device uuid.UUID, action string, params json.RawMessage, confirm string) (uuid.UUID, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	if err := j.failing[action]; err != nil {
		return uuid.Nil, err
	}
	var p map[string]any
	_ = json.Unmarshal(params, &p)
	run := uuid.New()
	j.calls = append(j.calls, call{device: device, action: action, params: p, confirm: confirm, system: c.IsSystem(), run: run})
	return run, nil
}

func (j *fakeJobs) Result(_ context.Context, _ access.Caller, run uuid.UUID) (RunResult, error) {
	j.mu.Lock()
	defer j.mu.Unlock()
	r, ok := j.results[run]
	if !ok {
		return RunResult{}, apperr.NotFound()
	}
	return r, nil
}

func (j *fakeJobs) last(action string) *call {
	j.mu.Lock()
	defer j.mu.Unlock()
	for i := len(j.calls) - 1; i >= 0; i-- {
		if j.calls[i].action == action {
			return &j.calls[i]
		}
	}
	return nil
}

func (j *fakeJobs) count(action string) int {
	j.mu.Lock()
	defer j.mu.Unlock()
	n := 0
	for _, c := range j.calls {
		if c.action == action {
			n++
		}
	}
	return n
}

type fix struct {
	t      *testing.T
	ctx    context.Context
	db     *database.DB
	svc    *Service
	agents *agents.Service
	jobs   *fakeJobs

	org, org2, site1, site2, siteO2 uuid.UUID
	host, host2                     uuid.UUID
	vm                              string

	admin, siteAdmin1, tech, otherAdmin access.Caller
}

func (f *fix) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fix) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fix) text(sql string, args ...any) string {
	f.t.Helper()
	var s *string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	if s == nil {
		return ""
	}
	return *s
}

func (f *fix) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fix) caller(email string, as ...rbac.Assignment) access.Caller {
	uid := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(uid, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: uid, Label: email, SourceIP: netip.MustParseAddr("203.0.113.9")})
}

func (f *fix) computer(org, site uuid.UUID, name string, online bool) uuid.UUID {
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	seen := any(nil)
	if online {
		seen = time.Now()
	}
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'windows', $4, now(), $5) RETURNING id`, org, site, name, key, seen)
}

func newFix(t *testing.T) *fix {
	t.Helper()
	inst := testdb.New(t)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	al := audit.New(inst.DB, time.Now)
	f := &fix{t: t, ctx: context.Background(), db: inst.DB, jobs: &fakeJobs{failing: map[string]error{}, results: map[uuid.UUID]RunResult{}}}
	f.agents = agents.New(inst.DB, al, nil, log)
	svc, err := New(inst.DB, al, f.jobs, f.agents, log)
	if err != nil {
		t.Fatal(err)
	}
	f.svc = svc
	f.svc.SetAddresses(func() []Address {
		return []Address{{URL: serverURL, KeyPin: strings.Repeat("ab", 32)}, {URL: "https://10.0.0.5"}}
	})
	f.agents.OnTokenEnrolled(svc.OnEnroll)
	f.org = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.site1 = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.org)
	f.site2 = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.org)
	f.org2 = f.id(`INSERT INTO organizations (name) VALUES ('Other') RETURNING id`)
	f.siteO2 = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Far') RETURNING id`, f.org2)
	f.host = f.computer(f.org, f.site1, "HV-1", true)
	f.host2 = f.computer(f.org, f.site1, "HV-2", true)
	f.vm = uuid.NewString()
	f.inventory(f.host, f.vm, "web-01", "running")
	f.exec(`INSERT INTO hyperv_guests (host_device_id, vm_id, organization_id, site_id, vm_name, state, bios_serial, macs)
		VALUES ($1, $2, $3, $4, 'web-01', 'running', '1234-5678', ARRAY['00155D010203'])`, f.host, f.vm, f.org, f.site1)
	f.admin = f.caller("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org})
	f.siteAdmin1 = f.caller("sa1@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.org, SiteID: f.site1})
	f.tech = f.caller("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.org})
	f.otherAdmin = f.caller("other@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.org2})
	return f
}

func (f *fix) inventory(host uuid.UUID, vmID, name, state string) {
	f.t.Helper()
	data, _ := json.Marshal(map[string]any{"vms": []map[string]any{{"id": vmID, "name": name, "state": state}}, "total": 1})
	f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data) VALUES ($1, 'hyperv', 'hyperv.inventory', '', now(), $2)
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET data = EXCLUDED.data`, host, data)
}

// green makes a green preflight result of this VM, finished a moment ago.
func (f *fix) green(host uuid.UUID, vmID string) uuid.UUID {
	f.t.Helper()
	run := uuid.New()
	at := time.Now()
	data, _ := json.Marshal(map[string]any{"ok": true, "step": "checked", "address": "rmm.example.test:443", "vmId": vmID, "os": "windows"})
	f.jobs.results[run] = RunResult{Device: host, Action: actionPreflight, Done: true, OK: true, FinishedAt: &at, Data: data}
	return run
}

func (f *fix) request(checkRun uuid.UUID) InstallInput {
	return InstallInput{Host: f.host, VMID: f.vm, CheckRun: checkRun, SiteID: f.site2, ServerURL: serverURL,
		Account: Account{User: ".\\hvtest", Password: hvaccess.Secret(secretPassword)}, Confirm: "install:web-01"}
}

func (f *fix) install() *Install {
	f.t.Helper()
	x, err := f.svc.Install(f.ctx, f.admin, f.request(f.green(f.host, f.vm)))
	if err != nil {
		f.t.Fatal(err)
	}
	return x
}

func code(err error) string {
	if ae, ok := apperr.As(err); ok {
		return ae.Code
	}
	return ""
}

// event is the host's answer to the start, as the jobs service hands it over.
func (f *fix) result(action string, host uuid.UUID, id uuid.UUID, ok bool, data any, errCode string) {
	f.t.Helper()
	params, _ := json.Marshal(map[string]any{"installId": id.String(), "vmId": f.vm})
	raw, _ := json.Marshal(data)
	err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.OnResult(f.ctx, tx, ResultEvent{Action: action, Device: host, OK: ok, Data: raw, ErrCode: errCode, Params: params})
	})
	if err != nil {
		f.t.Fatal(err)
	}
}

func (f *fix) state(id uuid.UUID) string {
	return f.text(`SELECT state FROM hyperv_agent_installs WHERE id = $1`, id)
}

func (f *fix) tokenRevoked(id uuid.UUID) bool {
	return f.count(`SELECT count(*) FROM enrollment_tokens t JOIN hyperv_agent_installs i ON i.token_id = t.id WHERE i.id = $1 AND t.revoked_at IS NOT NULL`, id) == 1
}

// enroll makes a real enrollment with the token the install put in the job's parameters.
func (f *fix) enroll(token, name string) (string, error) {
	pub, _, _ := ed25519.GenerateKey(rand.Reader)
	resp, err := f.agents.Enroll(f.ctx, netip.MustParseAddr("192.0.2.10"), agentproto.EnrollRequest{
		Token: token, PublicKey: base64.StdEncoding.EncodeToString(pub),
		Facts: agentproto.Facts{Hostname: name, Platform: "windows", Arch: "amd64", AgentVersion: "1"},
	})
	if err != nil {
		return "", err
	}
	return resp.DeviceID, nil
}

func (f *fix) tokenOf() string {
	c := f.jobs.last(actionStart)
	if c == nil {
		f.t.Fatal("no start job")
	}
	s, _ := c.params["token"].(string)
	return s
}

// ---------------------------------------------------------------------------------------------------------------------

func TestInstallStartsFromAGreenCheck(t *testing.T) {
	f := newFix(t)
	x := f.install()
	if x.State != hvaccess.InstallStateStarting || !x.Open || x.OS != "windows" || x.VMName != "web-01" {
		t.Fatalf("%+v", x)
	}
	c := f.jobs.last(actionStart)
	if c == nil || c.device != f.host || c.system {
		t.Fatalf("start call: %+v", c)
	}
	if c.confirm != actionStart+":web-01" {
		t.Errorf("confirm %q", c.confirm)
	}
	for k, want := range map[string]any{"vmId": f.vm, "vmName": "web-01", "installId": x.ID.String(), "opId": x.ID.String(), "serverUrl": serverURL,
		"keyPin": strings.Repeat("ab", 32), "guestUser": ".\\hvtest", "guestPassword": secretPassword} {
		if c.params[k] != want {
			t.Errorf("param %s = %v, want %v", k, c.params[k], want)
		}
	}
	token := f.tokenOf()
	if !strings.HasPrefix(token, agentproto.TokenPrefix) {
		t.Fatalf("token %q", token)
	}
	// The token: used once at most, an hour, site of the choice, never kept (nothing can show it again).
	if f.count(`SELECT count(*) FROM enrollment_tokens WHERE max_uses = 1 AND uses = 0 AND revoked_at IS NULL AND token_sealed IS NULL AND site_id = $1
		AND organization_id = $2 AND expires_at BETWEEN now() + interval '55 minutes' AND now() + interval '61 minutes'`, f.site2, f.org) != 1 {
		t.Fatal("the token is not one use, one hour, unkept, in the chosen site")
	}
	// No secret anywhere that is kept: the install row, the audit entries, the token's own row.
	for _, table := range []string{"hyperv_agent_installs", "audit_log", "enrollment_tokens"} {
		dump := f.text(`SELECT coalesce(string_agg(t::text, ' '), '') FROM ` + table + ` t`)
		if strings.Contains(dump, secretPassword) || strings.Contains(dump, token) {
			t.Errorf("a secret is in %s", table)
		}
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_start'`) != 1 {
		t.Error("no start audit row")
	}
	// The same install, a second time: the VM has an open install.
	_, err := f.svc.Install(f.ctx, f.admin, f.request(f.green(f.host, f.vm)))
	if code(err) != "already_running" {
		t.Fatalf("second install: %v", err)
	}
	if f.jobs.count(actionStart) != 1 {
		t.Error("a second start job was made")
	}
	// The install's own journal entry is an open Hyper-V operation on the VM. A second click during the install must still say
	// already_running (it said vm_busy in rc.33: the check found the install's own entry first), and so must a new check.
	f.exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, vm_id, vm_name, state) VALUES ($1, $2, $3, $4, 'agent_install', 'vm_agent_install_start', $5, 'web-01', 'running')`,
		uuid.New(), f.org, f.site1, f.host, f.vm)
	if _, err := f.svc.Install(f.ctx, f.admin, f.request(f.green(f.host, f.vm))); code(err) != "already_running" {
		t.Fatalf("a second click with the install's journal entry open: %v", err)
	}
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: f.request(f.green(f.host, f.vm)).ServerURL, Account: Account{User: "u", Password: hvaccess.Secret("p")}}); code(err) != "already_running" {
		t.Fatalf("a check during the install: %v", err)
	}
	f.exec(`DELETE FROM hyperv_operations WHERE kind = 'agent_install'`)
	// An install of the same VM from another host (a clone, or a move) is the same one install.
	f.inventory(f.host2, f.vm, "web-01", "running")
	in := f.request(f.green(f.host2, f.vm))
	in.Host = f.host2
	if _, err := f.svc.Install(f.ctx, f.admin, in); code(err) != "already_running" {
		t.Fatalf("install from another host: %v", err)
	}
}

func TestInstallNeedsAGreenFreshCheckOfThisVM(t *testing.T) {
	f := newFix(t)
	stale := uuid.New()
	old := time.Now().Add(-6 * time.Minute)
	f.jobs.results[stale] = RunResult{Device: f.host, Action: actionPreflight, Done: true, OK: true, FinishedAt: &old,
		Data: json.RawMessage(`{"ok":true,"vmId":"` + f.vm + `","os":"windows"}`)}
	red := uuid.New()
	now := time.Now()
	f.jobs.results[red] = RunResult{Device: f.host, Action: actionPreflight, Done: true, OK: true, FinishedAt: &now,
		Data: json.RawMessage(`{"ok":false,"step":"checking_route","code":"guest_no_route","address":"10.0.0.5:443","vmId":"` + f.vm + `","os":"windows"}`)}
	other := uuid.New()
	f.jobs.results[other] = RunResult{Device: f.host, Action: actionPreflight, Done: true, OK: true, FinishedAt: &now,
		Data: json.RawMessage(`{"ok":true,"vmId":"` + uuid.NewString() + `","os":"windows"}`)}
	wrongAction := uuid.New()
	f.jobs.results[wrongAction] = RunResult{Device: f.host, Action: actionProbe, Done: true, OK: true, FinishedAt: &now, Data: json.RawMessage(`{"ok":true}`)}
	otherHost := uuid.New()
	f.jobs.results[otherHost] = RunResult{Device: f.host2, Action: actionPreflight, Done: true, OK: true, FinishedAt: &now,
		Data: json.RawMessage(`{"ok":true,"vmId":"` + f.vm + `","os":"windows"}`)}
	running := uuid.New()
	f.jobs.results[running] = RunResult{Device: f.host, Action: actionPreflight}
	for name, run := range map[string]uuid.UUID{"stale": stale, "red": red, "another VM": other, "another action": wrongAction, "another host": otherHost,
		"still running": running, "unknown": uuid.New()} {
		_, err := f.svc.Install(f.ctx, f.admin, f.request(run))
		c := code(err)
		want := "check_needed"
		if name == "red" {
			want = "guest_no_route"
		}
		if name == "unknown" {
			want = "guest_not_ready"
		}
		if c != want {
			t.Errorf("%s: %v (code %q, want %q)", name, err, c, want)
		}
	}
	if f.count(`SELECT count(*) FROM hyperv_agent_installs`) != 0 || f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 || f.jobs.count(actionStart) != 0 {
		t.Fatal("a row, a token or a job was made without a green check")
	}
}

func TestInstallChecksTheRequest(t *testing.T) {
	f := newFix(t)
	run := f.green(f.host, f.vm)
	try := func(name string, mut func(*InstallInput), c access.Caller, want string) {
		t.Helper()
		in := f.request(run)
		mut(&in)
		_, err := f.svc.Install(f.ctx, c, in)
		switch {
		case want == "forbidden" && errors.Is(err, apperr.ErrForbidden), want == "not_found" && errors.Is(err, apperr.ErrNotFound), code(err) == want:
		default:
			t.Errorf("%s: %v (code %q, want %q)", name, err, code(err), want)
		}
	}
	try("a wrong confirmation", func(in *InstallInput) { in.Confirm = "install:other" }, f.admin, "validation_failed")
	try("no password", func(in *InstallInput) { in.Account.Password = nil }, f.admin, "validation_failed")
	try("no account", func(in *InstallInput) { in.Account.User = "" }, f.admin, "validation_failed")
	try("a password with a NUL", func(in *InstallInput) { in.Account.Password = hvaccess.Secret("a\x00b") }, f.admin, "validation_failed")
	try("an address of the caller's own choosing", func(in *InstallInput) { in.ServerURL = "https://evil.example" }, f.admin, "validation_failed")
	try("a site of another organization", func(in *InstallInput) { in.SiteID = f.siteO2 }, f.admin, "not_found")
	try("a VM the host does not have", func(in *InstallInput) { in.VMID = uuid.NewString() }, f.admin, "not_found")
	try("a technician (no hyperv.manage)", func(in *InstallInput) {}, f.tech, "forbidden")
	try("another organization's administrator", func(in *InstallInput) {}, f.otherAdmin, "not_found")
	// A site administrator of site 1 may enroll into site 1 only: site 2 of the same organization is out of their rights.
	try("a site the caller may not see or enroll into", func(in *InstallInput) {}, f.siteAdmin1, "not_found")
	if f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 || f.jobs.count(actionStart) != 0 {
		t.Fatal("a token or a job was made for a refused request")
	}
	// the same request, with a site the caller may use, works
	in := f.request(run)
	in.SiteID = f.site1
	if _, err := f.svc.Install(f.ctx, f.siteAdmin1, in); err != nil {
		t.Fatal(err)
	}
}

func TestInstallRefusesAVMThatCannotTakeIt(t *testing.T) {
	f := newFix(t)
	run := f.green(f.host, f.vm)
	f.inventory(f.host, f.vm, "web-01", "off")
	if _, err := f.svc.Install(f.ctx, f.admin, f.request(run)); code(err) != "vm_not_running" {
		t.Fatalf("an off VM: %v", err)
	}
	f.inventory(f.host, f.vm, "web-01", "running")
	// an open Hyper-V operation on the VM
	f.exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, vm_id, vm_name, state) VALUES ($1, $2, $3, $4, 'job', 'checkpoint_create', $5, 'web-01', 'running')`,
		uuid.New(), f.org, f.site1, f.host, f.vm)
	if _, err := f.svc.Install(f.ctx, f.admin, f.request(run)); code(err) != "vm_busy" {
		t.Fatalf("a busy VM: %v", err)
	}
	f.exec(`UPDATE hyperv_operations SET state = 'succeeded', settled_at = now()`)
	// a VM linked to a computer whose agent is online has an agent already
	guest := f.computer(f.org, f.site1, "web-01", true)
	f.exec(`UPDATE hyperv_guests SET guest_device_id = $2, link_state = 'linked', link_basis = 'operator' WHERE vm_id = $1`, f.vm, guest)
	_, err := f.svc.Install(f.ctx, f.admin, f.request(run))
	if code(err) != "already_installed" {
		t.Fatalf("a VM with an agent: %v", err)
	}
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, Account: Account{User: "u", Password: hvaccess.Secret("p")}}); code(err) != "already_installed" {
		t.Fatalf("a check of a VM with an agent: %v", err)
	}
	// a linked computer that is offline does not stop it
	f.exec(`UPDATE devices SET agent_last_seen_at = now() - interval '1 hour' WHERE id = $1`, guest)
	if _, err := f.svc.Install(f.ctx, f.admin, f.request(run)); err != nil {
		t.Fatalf("a VM whose linked computer is offline: %v", err)
	}
}

func TestAFailedStartRevokesTheToken(t *testing.T) {
	f := newFix(t)
	f.jobs.failing[actionStart] = apperr.Conflict("step_up_required", "x")
	_, err := f.svc.Install(f.ctx, f.admin, f.request(f.green(f.host, f.vm)))
	if code(err) != "step_up_required" {
		t.Fatal(err)
	}
	id := f.id(`SELECT id FROM hyperv_agent_installs`)
	if f.state(id) != hvaccess.InstallStateFailed || !f.tokenRevoked(id) {
		t.Fatalf("state %s, revoked %v", f.state(id), f.tokenRevoked(id))
	}
	if f.text(`SELECT failure_code FROM hyperv_agent_installs`) != "step_up_required" {
		t.Error("the failure code is not kept")
	}
	// the VM is free again
	f.jobs.failing = map[string]error{}
	if _, err := f.svc.Install(f.ctx, f.admin, f.request(f.green(f.host, f.vm))); err != nil {
		t.Fatal(err)
	}
}

func TestHostAnswersMoveTheInstall(t *testing.T) {
	f := newFix(t)
	x := f.install()
	// another host's answer for this install is nothing
	f.result(actionStart, f.host2, x.ID, true, map[string]any{}, "")
	if f.state(x.ID) != hvaccess.InstallStateStarting {
		t.Fatal("another host's result moved the install")
	}
	f.result(actionStart, f.host, x.ID, true, map[string]any{"opId": x.ID.String()}, "")
	if f.state(x.ID) != hvaccess.InstallStateInstalling {
		t.Fatalf("state %s", f.state(x.ID))
	}
	// progress: a step in the fixed list, known
	f.result(actionStatus, f.host, x.ID, true, map[string]any{"known": true, "step": "downloading", "ok": true, "vmState": "running"}, "")
	got, err := f.svc.Get(f.ctx, f.admin, x.ID)
	if err != nil || got.Step != "downloading" || !got.ProgressKnown {
		t.Fatalf("%+v %v", got, err)
	}
	// hostile progress: a step that is not in the list, a code with markup: nothing is kept
	f.result(actionStatus, f.host, x.ID, true, map[string]any{"known": true, "step": "<img src=x onerror=alert(1)>", "ok": true, "vmState": "running"}, "")
	got, _ = f.svc.Get(f.ctx, f.admin, x.ID)
	if got.Step != "downloading" {
		t.Fatalf("a step outside the list was kept: %q", got.Step)
	}
	f.result(actionStatus, f.host, x.ID, true, map[string]any{"known": true, "step": "failed", "ok": false, "code": "<b>x;DROP</b>", "vmState": "running"}, "")
	got, _ = f.svc.Get(f.ctx, f.admin, x.ID)
	if got.State != hvaccess.InstallStateFailed || got.FailureCode != "install_failed" || !got.CleanupOffered || !f.tokenRevoked(x.ID) {
		t.Fatalf("a failed install: %+v", got)
	}
}

func TestAGuestThatStopsFailsTheInstall(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	f.result(actionStatus, f.host, x.ID, true, map[string]any{"known": false, "vmState": "off"}, "")
	got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
	if got.State != hvaccess.InstallStateFailed || got.FailureCode != "guest_stopped" || !got.CleanupOffered || !f.tokenRevoked(x.ID) {
		t.Fatalf("%+v", got)
	}
}

func TestARefusedStart(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, false, nil, "guest_auth_failed")
	got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
	// nothing was written in the guest, so there is nothing to clean up, and the token is revoked
	if got.State != hvaccess.InstallStateFailed || got.FailureCode != "guest_auth_failed" || got.CleanupOffered || !f.tokenRevoked(x.ID) {
		t.Fatalf("%+v", got)
	}
	y := f.install()
	f.result(actionStart, f.host, y.ID, false, nil, "install_failed")
	got, _ = f.svc.Get(f.ctx, f.admin, y.ID)
	if got.FailureCode != "install_failed" || !got.CleanupOffered {
		t.Fatalf("%+v", got)
	}
}

// A computer enrolls with the token: it is in the host's organization, the VM is linked to it with the unconfirmed evidence, the install
// is enrolled and the token is revoked. Then the computer's hardware report confirms it, and the install is done.
func TestEnrollmentLinksAndConfirms(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	dev, err := f.enroll(f.tokenOf(), "web-01")
	if err != nil {
		t.Fatal(err)
	}
	got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
	if got.State != hvaccess.InstallStateEnrolled || got.Device == nil || got.Device.ID.String() != dev || got.LinkEvidence != hvaccess.LinkEvidenceInstallTokenUnconfirmed || got.EnrolledAt == nil {
		t.Fatalf("%+v", got)
	}
	if f.text(`SELECT organization_id::text FROM devices WHERE id = $1`, uuid.MustParse(dev)) != f.org.String() || f.text(`SELECT site_id::text FROM devices WHERE id = $1`, uuid.MustParse(dev)) != f.site2.String() {
		t.Error("the computer is not in the host's organization and the chosen site")
	}
	if f.text(`SELECT link_state || '/' || link_basis || '/' || guest_device_id::text FROM hyperv_guests WHERE vm_id = $1`, f.vm) != "linked/install_token_unconfirmed/"+dev {
		t.Fatalf("link: %s", f.text(`SELECT link_state || '/' || link_basis FROM hyperv_guests WHERE vm_id = $1`, f.vm))
	}
	if !f.tokenRevoked(x.ID) || f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_enrolled'`) != 1 {
		t.Error("the token is not revoked, or the enrollment is not audited")
	}
	// the token cannot be used again
	if _, err := f.enroll(f.tokenOf(), "web-02"); err == nil {
		t.Error("the token enrolled a second computer")
	}
	// Tick: no hardware report yet and the window is open: still enrolled
	f.svc.Tick(f.ctx)
	if f.state(x.ID) != hvaccess.InstallStateEnrolled {
		t.Fatalf("state %s", f.state(x.ID))
	}
	// The computer reports the VM's serial number: confirmed, and with its agent online, done.
	f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('a', 64), '{"system":{"serial":"1234-5678"},"interfaces":[{"mac":"AA-BB-CC-DD-EE-FF"}]}')`, uuid.MustParse(dev))
	f.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, uuid.MustParse(dev))
	f.svc.Tick(f.ctx)
	got, _ = f.svc.Get(f.ctx, f.admin, x.ID)
	if got.State != hvaccess.InstallStateDone || got.LinkEvidence != hvaccess.LinkEvidenceInstallTokenConfirmed || got.Open || got.EndedAt == nil {
		t.Fatalf("%+v", got)
	}
	if f.text(`SELECT link_basis FROM hyperv_guests WHERE vm_id = $1`, f.vm) != "install_token_confirmed" {
		t.Error("the link is not confirmed")
	}
	// the VM is free again
	if f.count(`SELECT count(*) FROM hyperv_agent_installs WHERE state IN ('pending', 'starting', 'installing', 'enrolled')`) != 0 {
		t.Error("an install is still open")
	}
}

// A computer whose own report contradicts the VM is shown as a proposal, and nothing is revoked beyond the token. This is the proof's I11
// (a token used by a different device), which cannot be run from a guest: the token is sealed and gone there. The token cannot enroll a second computer
// (the single-use check in the enrollment test above).
func TestEnrollmentThatContradictsTheVm(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	dev, err := f.enroll(f.tokenOf(), "web-01")
	if err != nil {
		t.Fatal(err)
	}
	d := uuid.MustParse(dev)
	f.exec(`INSERT INTO device_inventory (device_id, hash, data) VALUES ($1, repeat('b', 64), '{"system":{"serial":"OTHER-SERIAL"},"interfaces":[{"mac":"AA-BB-CC-DD-EE-FF"}]}')`, d)
	f.exec(`UPDATE devices SET agent_last_seen_at = now() WHERE id = $1`, d)
	f.svc.Tick(f.ctx)
	got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
	if got.State != hvaccess.InstallStateEnrolledUnverified || got.FailureCode != "enrolled_unverified" || got.Open {
		t.Fatalf("%+v", got)
	}
	if f.text(`SELECT link_state FROM hyperv_guests WHERE vm_id = $1`, f.vm) != "proposed" || f.text(`SELECT guest_device_id::text FROM hyperv_guests WHERE vm_id = $1`, f.vm) != "" {
		t.Error("the link is not a proposal")
	}
	if f.count(`SELECT count(*) FROM hyperv_guests WHERE vm_id = $1 AND $2 = ANY (candidates)`, f.vm, d) != 1 {
		t.Error("the computer is not the proposal")
	}
	if f.count(`SELECT count(*) FROM devices WHERE id = $1`, d) != 1 {
		t.Error("the computer was removed")
	}
}

// A token of another organization's site cannot link: the hook sees the token's organization is not the host's.
func TestEnrollmentFromAnotherOrganizationIsNotLinked(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	// Swap the install's token for one made in another organization (which this package never does): the hook still refuses to link.
	_, secret, err := f.agents.CreateInstallToken(f.ctx, f.otherAdmin, f.siteO2, "x", time.Hour)
	if err != nil {
		t.Fatal(err)
	}
	foreign := f.id(`SELECT id FROM enrollment_tokens WHERE organization_id = $1`, f.org2)
	f.exec(`UPDATE hyperv_agent_installs SET token_id = $2 WHERE id = $1`, x.ID, foreign)
	dev, err := f.enroll(secret, "web-01")
	if err != nil {
		t.Fatal(err)
	}
	got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
	if got.State != hvaccess.InstallStateEnrolledUnverified || got.LinkEvidence != "" {
		t.Fatalf("%+v", got)
	}
	if f.text(`SELECT link_state FROM hyperv_guests WHERE vm_id = $1`, f.vm) == "linked" {
		t.Fatal("a computer of another organization was linked")
	}
	if f.text(`SELECT organization_id::text FROM devices WHERE id = $1`, uuid.MustParse(dev)) != f.org2.String() {
		t.Error("the foreign token put the computer in another organization than its own")
	}
}

// Another person's token, or none: the hook leaves it alone.
func TestEnrollmentWithAnOrdinaryTokenIsNotAnInstall(t *testing.T) {
	f := newFix(t)
	x := f.install()
	tok, err := f.agents.CreateToken(f.ctx, f.admin, f.site1, agents.TokenInput{Name: "ordinary", ExpiresInDays: 1})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.enroll(tok.Secret, "pc-1"); err != nil {
		t.Fatal(err)
	}
	if f.state(x.ID) != hvaccess.InstallStateStarting || f.text(`SELECT link_state FROM hyperv_guests WHERE vm_id = $1`, f.vm) != "none" {
		t.Fatal("an ordinary enrollment moved an install")
	}
}

func TestTheWatcherEndsWhatRanOut(t *testing.T) {
	f := newFix(t)
	age := func(id uuid.UUID, d time.Duration) {
		f.exec(`UPDATE hyperv_agent_installs SET created_at = now() - $2::interval, updated_at = now() - $2::interval WHERE id = $1`, id, d.String())
	}
	// pending for more than two minutes: the server died after minting the token and before the job
	x := f.install()
	f.exec(`UPDATE hyperv_agent_installs SET state = 'pending' WHERE id = $1`, x.ID)
	age(x.ID, 3*time.Minute)
	f.svc.Tick(f.ctx)
	if f.state(x.ID) != hvaccess.InstallStateFailed || f.text(`SELECT failure_code FROM hyperv_agent_installs WHERE id = $1`, x.ID) != "setup_timeout" || !f.tokenRevoked(x.ID) {
		t.Fatalf("pending: %s", f.state(x.ID))
	}
	// pending but young: left alone
	y := f.install()
	f.exec(`UPDATE hyperv_agent_installs SET state = 'pending' WHERE id = $1`, y.ID)
	f.svc.Tick(f.ctx)
	if f.state(y.ID) != hvaccess.InstallStatePending || f.tokenRevoked(y.ID) {
		t.Fatalf("a young pending install was ended")
	}
	f.exec(`UPDATE hyperv_agent_installs SET state = 'canceled', ended_at = now() WHERE id = $1`, y.ID)
	// starting with no answer for five minutes
	z := f.install()
	age(z.ID, 6*time.Minute)
	f.svc.Tick(f.ctx)
	if f.state(z.ID) != hvaccess.InstallStateFailed || !f.tokenRevoked(z.ID) {
		t.Fatalf("starting: %s", f.state(z.ID))
	}
	// installing with unknown progress for ten minutes: enrollment_failed; with progress it waits longer
	a := f.install()
	f.result(actionStart, f.host, a.ID, true, map[string]any{}, "")
	age(a.ID, 11*time.Minute)
	f.exec(`UPDATE hyperv_agent_installs SET detail = detail || '{"progressKnown": true}' WHERE id = $1`, a.ID)
	f.svc.Tick(f.ctx)
	if f.state(a.ID) != hvaccess.InstallStateInstalling {
		t.Fatalf("a known-progress install ended early: %s", f.state(a.ID))
	}
	f.exec(`UPDATE hyperv_agent_installs SET detail = detail - 'progressKnown' WHERE id = $1`, a.ID)
	f.svc.Tick(f.ctx)
	got, _ := f.svc.Get(f.ctx, f.admin, a.ID)
	if got.State != hvaccess.InstallStateFailed || got.FailureCode != "enrollment_failed" || !got.CleanupOffered || !f.tokenRevoked(a.ID) {
		t.Fatalf("installing: %+v", got)
	}
}

func TestTheWatcherAsksForProgressOncePerPoll(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.result(actionStart, f.host, x.ID, true, map[string]any{}, "")
	f.svc.Tick(f.ctx)
	f.svc.Tick(f.ctx)
	if f.jobs.count(actionStatus) != 1 {
		t.Fatalf("%d status reads", f.jobs.count(actionStatus))
	}
	c := f.jobs.last(actionStatus)
	if !c.system || c.params["installId"] != x.ID.String() || c.params["vmId"] != f.vm || c.device != f.host {
		t.Fatalf("%+v", c)
	}
	if _, has := c.params["guestPassword"]; has {
		t.Fatal("the progress read carries a credential")
	}
}

func TestCancel(t *testing.T) {
	f := newFix(t)
	x := f.install()
	// somebody who did not start it and may not manage the host
	if _, err := f.svc.Cancel(f.ctx, f.tech, x.ID); err == nil {
		t.Fatal("a technician canceled an install")
	}
	got, err := f.svc.Cancel(f.ctx, f.admin, x.ID)
	if err != nil {
		t.Fatal(err)
	}
	if got.State != hvaccess.InstallStateCanceled || !got.CleanupOffered || !f.tokenRevoked(x.ID) || f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_cancel'`) != 1 {
		t.Fatalf("%+v", got)
	}
	// a revoked token enrolls nobody
	if _, err := f.enroll(f.tokenOf(), "web-01"); err == nil {
		t.Fatal("a canceled install's token enrolled a computer")
	}
	// nothing to cancel any more
	if _, err := f.svc.Cancel(f.ctx, f.admin, x.ID); code(err) != "not_cancelable" {
		t.Fatalf("%v", err)
	}
	// another organization sees nothing
	if _, err := f.svc.Cancel(f.ctx, f.otherAdmin, x.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("%v", err)
	}
	// an install that enrolled cannot be canceled
	y := f.install()
	f.result(actionStart, f.host, y.ID, true, map[string]any{}, "")
	if _, err := f.enroll(f.tokenOf(), "web-01"); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.Cancel(f.ctx, f.admin, y.ID); code(err) != "not_cancelable" {
		t.Fatalf("%v", err)
	}
}

func TestCleanup(t *testing.T) {
	f := newFix(t)
	x := f.install()
	acct := func() Account { return Account{User: "u", Password: hvaccess.Secret(secretPassword)} }
	if _, err := f.svc.Cleanup(f.ctx, f.admin, CleanupInput{ID: x.ID, Account: acct(), Confirm: "cleanup:web-01"}); code(err) != "cleanup_not_offered" {
		t.Fatalf("an open install: %v", err)
	}
	f.result(actionStart, f.host, x.ID, false, nil, "install_failed")
	if _, err := f.svc.Cleanup(f.ctx, f.admin, CleanupInput{ID: x.ID, Account: acct(), Confirm: "cleanup:other"}); code(err) != "validation_failed" {
		t.Fatalf("a wrong confirmation: %v", err)
	}
	if _, err := f.svc.Cleanup(f.ctx, f.tech, CleanupInput{ID: x.ID, Account: acct(), Confirm: "cleanup:web-01"}); err == nil {
		t.Fatal("a technician cleaned up")
	}
	if _, err := f.svc.Cleanup(f.ctx, f.otherAdmin, CleanupInput{ID: x.ID, Account: acct(), Confirm: "cleanup:web-01"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("another organization: %v", err)
	}
	run, err := f.svc.Cleanup(f.ctx, f.admin, CleanupInput{ID: x.ID, Account: acct(), Confirm: "cleanup:web-01"})
	if err != nil || run == uuid.Nil {
		t.Fatal(err)
	}
	c := f.jobs.last(actionCleanup)
	if c == nil || c.confirm != actionCleanup+":web-01" || c.params["installId"] != x.ID.String() || c.params["os"] != "windows" {
		t.Fatalf("%+v", c)
	}
	if f.count(`SELECT count(*) FROM audit_log WHERE action = 'hyperv.agent_install_cleanup'`) != 1 {
		t.Error("the clean-up is not audited")
	}
	f.result(actionCleanup, f.host, x.ID, true, map[string]any{"ok": true, "removed": 3}, "")
	if got, _ := f.svc.Get(f.ctx, f.admin, x.ID); got.CleanupOffered {
		t.Error("the clean-up is still offered after it worked")
	}
	dump := f.text(`SELECT coalesce(string_agg(t::text, ' '), '') FROM audit_log t`)
	if strings.Contains(dump, secretPassword) {
		t.Error("the password is in the audit log")
	}
}

func TestOptionsAndVisibility(t *testing.T) {
	f := newFix(t)
	o, err := f.svc.Options(f.ctx, f.admin, f.host, f.vm)
	if err != nil {
		t.Fatal(err)
	}
	if o.VMName != "web-01" || len(o.Sites) != 2 || len(o.Addresses) != 2 || !o.Addresses[0].Default || o.Addresses[1].Default || o.Blocked != "" || !o.Windows || !o.Linux {
		t.Fatalf("%+v", o)
	}
	// a site administrator of site 1 sees site 1 only
	o, _ = f.svc.Options(f.ctx, f.siteAdmin1, f.host, f.vm)
	if len(o.Sites) != 1 || o.Sites[0].ID != f.site1 {
		t.Fatalf("%+v", o.Sites)
	}
	if _, err := f.svc.Options(f.ctx, f.otherAdmin, f.host, f.vm); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("another organization: %v", err)
	}
	if _, err := f.svc.Options(f.ctx, f.tech, f.host, f.vm); !errors.Is(err, apperr.ErrForbidden) {
		t.Fatalf("a technician: %v", err)
	}
	if _, err := f.svc.Options(f.ctx, f.admin, f.host, uuid.NewString()); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("an unknown VM: %v", err)
	}
	x := f.install()
	o, _ = f.svc.Options(f.ctx, f.admin, f.host, f.vm)
	if o.Open == nil || o.Open.ID != x.ID || o.Blocked != "already_running" {
		t.Fatalf("%+v", o)
	}
	if _, err := f.svc.Get(f.ctx, f.otherAdmin, x.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatalf("another organization reads an install: %v", err)
	}
	// the probe starts a read as the caller, with no credential
	if _, err := f.svc.Probe(f.ctx, f.admin, f.host, f.vm); err != nil {
		t.Fatal(err)
	}
	if c := f.jobs.last(actionProbe); c == nil || c.system || len(c.params) != 1 {
		t.Fatalf("%+v", c)
	}
	if _, err := f.svc.Probe(f.ctx, f.otherAdmin, f.host, f.vm); !errors.Is(err, apperr.ErrNotFound) {
		t.Fatal(err)
	}
}

func TestCheckStartsThePreflightWithTheAccount(t *testing.T) {
	f := newFix(t)
	in := CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, Account: Account{User: "u", Password: hvaccess.Secret(secretPassword)}}
	run, err := f.svc.Check(f.ctx, f.admin, in)
	if err != nil || run == uuid.Nil {
		t.Fatal(err)
	}
	c := f.jobs.last(actionPreflight)
	if c == nil || c.params["os"] != "windows" || c.params["serverUrl"] != serverURL || c.params["guestPassword"] != secretPassword || c.confirm != "" {
		t.Fatalf("%+v", c)
	}
	if f.count(`SELECT count(*) FROM hyperv_agent_installs`) != 0 || f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 {
		t.Fatal("a check made a row or a token")
	}
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: "https://evil.example", Account: Account{User: "u", Password: hvaccess.Secret("p")}}); code(err) != "validation_failed" {
		t.Fatalf("%v", err)
	}
}

func TestGuardAndBlockers(t *testing.T) {
	f := newFix(t)
	guard := func() error {
		return f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return f.svc.GuardVM(f.ctx, tx, f.host, strings.ToUpper(f.vm), "hyperv.vm_turn_off")
		})
	}
	if err := guard(); err != nil {
		t.Fatal(err)
	}
	x := f.install()
	if code(guard()) != "agent_install_running" {
		t.Fatalf("the guard did not refuse: %v", guard())
	}
	var list []blockers.Blocker
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) (err error) { list, err = blockers.BlockersOf(f.ctx, tx, f.host); return }); err != nil {
		t.Fatal(err)
	}
	if len(list) != 1 || list[0].Kind != "agent_install" || list[0].OperationID != x.ID || list[0].VMName != "web-01" {
		t.Fatalf("%+v", list)
	}
	if blockers.BlockedError("HV-1", list) == nil {
		t.Error("the blockers do not refuse")
	}
	f.exec(`UPDATE hyperv_agent_installs SET state = 'failed', ended_at = now() WHERE id = $1`, x.ID)
	if err := guard(); err != nil {
		t.Fatalf("an ended install still guards: %v", err)
	}
}

func TestOnlyAllowedKeysAreKeptInDetail(t *testing.T) {
	f := newFix(t)
	x := f.install()
	err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return mergeDetail(f.ctx, tx, x.ID, map[string]any{"password": "x"}) })
	if err == nil {
		t.Fatal("a key outside the allowed list was kept")
	}
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return mergeDetail(f.ctx, tx, x.ID, map[string]any{"step": strings.Repeat("x", 3000)})
	}); err == nil {
		t.Fatal("a huge value was kept")
	}
}

func TestEndedInstallsArePurged(t *testing.T) {
	f := newFix(t)
	x := f.install()
	f.exec(`UPDATE hyperv_agent_installs SET state = 'failed', ended_at = now() - interval '91 days' WHERE id = $1`, x.ID)
	if err := f.svc.purge(f.ctx); err != nil {
		t.Fatal(err)
	}
	if f.count(`SELECT count(*) FROM hyperv_agent_installs`) != 0 {
		t.Fatal("an old install was kept")
	}
}

func TestOnResultIgnoresOtherActionsAndBadParameters(t *testing.T) {
	f := newFix(t)
	x := f.install()
	err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		for _, ev := range []ResultEvent{
			{Action: "hyperv.vm_list", Device: f.host, OK: true},
			{Action: actionStart, Device: f.host, OK: true, Params: []byte(`not json`)},
			{Action: actionStart, Device: f.host, OK: true, Params: []byte(`{"installId":"nope"}`)},
			{Action: actionStatus, Device: f.host, OK: true, Params: []byte(`{"installId":"` + uuid.NewString() + `"}`)},
			{Action: actionStatus, Device: f.host, OK: true, Params: []byte(`{"installId":"` + x.ID.String() + `"}`), Data: []byte(`{"unknown": `)},
		} {
			if err := f.svc.OnResult(f.ctx, tx, ev); err != nil {
				return err
			}
		}
		return nil
	})
	if err != nil {
		t.Fatal(err)
	}
	if f.state(x.ID) != hvaccess.InstallStateStarting {
		t.Fatalf("state %s", f.state(x.ID))
	}
}
