//go:build integration

package ntpfleet

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"slices"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// fakeRunner records the jobs the service starts.
type fakeRunner struct {
	mu      sync.Mutex
	winmod  []jobs.WinmodInput
	native  []jobs.NativeJob
	devices []uuid.UUID
	err     error
}

func (r *fakeRunner) RunWinmod(_ context.Context, _ access.Caller, in jobs.WinmodInput) (*jobs.WinmodRun, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.err != nil {
		return nil, r.err
	}
	r.winmod = append(r.winmod, in)
	return &jobs.WinmodRun{Action: in.Action, RunID: uuid.New()}, nil
}

func (r *fakeRunner) CreateNativeJob(_ context.Context, _ access.Caller, device uuid.UUID, in jobs.NativeJob) (*jobs.Job, error) {
	r.mu.Lock()
	defer r.mu.Unlock()
	if r.err != nil {
		return nil, r.err
	}
	r.native = append(r.native, in)
	r.devices = append(r.devices, device)
	return &jobs.Job{}, nil
}

func (r *fakeRunner) reset() { r.winmod, r.native, r.devices, r.err = nil, nil, nil, nil }

func (r *fakeRunner) actions() []string {
	var out []string
	for _, w := range r.winmod {
		out = append(out, w.Action)
	}
	return out
}

type fixture struct {
	t     *testing.T
	ctx   context.Context
	db    *database.DB
	svc   *Service
	run   *fakeRunner
	clock time.Time
	// later holds the follow-up reads the service would start on their own; flush runs them. busy says the apply runs
	// have not finished.
	later  []func()
	busy   bool
	acme   uuid.UUID
	hq     uuid.UUID
	branch uuid.UUID
	group  uuid.UUID
	globex uuid.UUID
	plant  uuid.UUID

	super, orgAdmin, siteAdmin, branchAdmin, reader, globexAdmin access.Caller
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB, run: &fakeRunner{}, clock: time.Now()}
	f.svc = New(inst.DB, audit.New(inst.DB, nil), f.run, slog.New(slog.NewTextHandler(io.Discard, nil)))
	f.svc.now = func() time.Time { return f.clock }
	f.svc.later = func(fn func()) { f.later = append(f.later, fn) }
	f.svc.open = func(context.Context, []uuid.UUID) (bool, error) { return f.busy, nil }
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.branch = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	f.group = f.id(`INSERT INTO device_groups (organization_id, site_id, name) VALUES ($1, $2, 'Servers') RETURNING id`, f.acme, f.hq)
	f.globex = f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	f.plant = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, f.globex)
	f.super = f.user("super@example.com", rbac.Assignment{Role: rbac.RoleSuperAdmin})
	f.orgAdmin = f.user("org@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.siteAdmin = f.user("hq@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	f.branchAdmin = f.user("branch@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.branch})
	f.reader = f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	f.globexAdmin = f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	return f
}

// flush runs the follow-up reads that were held back.
func (f *fixture) flush() {
	l := f.later
	f.later = nil
	for _, fn := range l {
		fn()
	}
}

func (f *fixture) id(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { _, err := tx.Exec(f.ctx, sql, args...); return err }); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) count(sql string, args ...any) int {
	f.t.Helper()
	var n int
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&n) }); err != nil {
		f.t.Fatal(err)
	}
	return n
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

// device enrolls a computer; online says its agent is connected now.
func (f *fixture) device(org, site uuid.UUID, name, platform string, online bool) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	until := f.clock.Add(-time.Hour)
	if online {
		until = f.clock.Add(time.Hour)
	}
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_online_until)
		VALUES ($1, $2, $3, $3, $4, $5, now() - interval '1 day', $6) RETURNING id`, org, site, name, platform, key, until)
}

// winStatus stores ntp.status's snapshot.
func (f *fixture) winStatus(device uuid.UUID, zone, servers string, domain map[string]any) {
	f.t.Helper()
	data, _ := json.Marshal(map[string]any{
		"timezone": map[string]any{"id": zone}, "service": map[string]any{"state": "Running", "source": "time.windows.com", "offsetMs": 12.5},
		"config": map[string]any{"ntpServer": servers, "type": "NTP"}, "peers": []any{}, "domain": domain, "systemTimeUtc": "2026-12-12T00:00:00Z",
	})
	f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, data) VALUES ($1, 'ntp', 'ntp.status', '', $2, $3)
		ON CONFLICT (device_id, action, params_hash) DO UPDATE SET data = EXCLUDED.data, taken_at = EXCLUDED.taken_at`, device, f.clock, data)
}

func (f *fixture) linStatus(device uuid.UUID, st LinuxStatus, age time.Duration) {
	f.t.Helper()
	data, _ := json.Marshal(st)
	f.exec(`INSERT INTO ntp_device_state (device_id, linux_data, linux_taken_at) VALUES ($1, $2, $3)
		ON CONFLICT (device_id) DO UPDATE SET linux_data = EXCLUDED.linux_data, linux_taken_at = EXCLUDED.linux_taken_at`, device, data, f.clock.Add(-age))
}

func (f *fixture) policy(c access.Caller, in PolicyInput) *Policy {
	f.t.Helper()
	p, err := f.svc.CreatePolicy(f.ctx, c, in)
	if err != nil {
		f.t.Fatal(err)
	}
	return p
}

func (f *fixture) state(device uuid.UUID) (attempts int, note string) {
	f.t.Helper()
	_ = f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT apply_attempts, last_apply_note FROM ntp_device_state WHERE device_id = $1`, device).Scan(&attempts, &note)
	})
	return attempts, note
}

func TestPolicyLifecycleAndAccess(t *testing.T) {
	f := newFixture(t)
	p := f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "Time.Example.com pool.example", WindowsTimezone: "UTC", LinuxTimezone: "UTC"})
	if p.NTPServers != "time.example.com pool.example" || p.TargetName != "Acme" || !p.Enabled || !p.CanEdit || p.UpdatedBy != "org@example.com" || p.SiteID != nil {
		t.Fatalf("%+v", p)
	}
	if _, err := f.svc.CreatePolicy(f.ctx, f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "x.example"}); err == nil || !strings.Contains(err.Error(), "already has") {
		t.Errorf("a second organization policy: %v", err)
	}
	s := f.policy(f.siteAdmin, PolicyInput{Scope: ScopeSite, TargetID: f.hq, NTPServers: "hq.example"})
	g := f.policy(f.siteAdmin, PolicyInput{Scope: ScopeGroup, TargetID: f.group, WindowsTimezone: "Pacific Standard Time"})
	if s.TargetName != "HQ" || s.SiteID == nil || *s.SiteID != f.hq || g.TargetName != "Servers" || g.GroupID == nil {
		t.Fatalf("site/group: %+v %+v", s, g)
	}

	// Who may do what.
	if _, err := f.svc.CreatePolicy(f.ctx, f.siteAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: uuid.New(), NTPServers: "x.example"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("unknown organization: %v", err)
	}
	if _, err := f.svc.CreatePolicy(f.ctx, f.siteAdmin, PolicyInput{Scope: ScopeSite, TargetID: f.branch, NTPServers: "x.example"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another site's: %v", err)
	}
	if _, err := f.svc.CreatePolicy(f.ctx, f.siteAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "x.example"}); err == nil {
		t.Error("a site administrator made an organization policy")
	}
	if _, err := f.svc.CreatePolicy(f.ctx, f.reader, PolicyInput{Scope: ScopeSite, TargetID: f.hq, NTPServers: "x.example"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("read only: %v", err)
	}
	if _, err := f.svc.CreatePolicy(f.ctx, f.globexAdmin, PolicyInput{Scope: ScopeSite, TargetID: f.hq, NTPServers: "x.example"}); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's: %v", err)
	}
	if err := f.svc.DeletePolicy(f.ctx, f.reader, s.ID); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("delete as reader: %v", err)
	}
	if err := f.svc.DeletePolicy(f.ctx, f.branchAdmin, s.ID); err == nil {
		t.Error("a site administrator of another site deleted it")
	}

	// What each caller lists.
	for name, c := range map[string]access.Caller{"super": f.super, "org admin": f.orgAdmin, "reader": f.reader} {
		list, err := f.svc.ListPolicies(f.ctx, c, f.acme)
		if err != nil || len(list) != 3 || list[0].Scope != ScopeOrganization || list[1].Scope != ScopeSite || list[2].Scope != ScopeGroup {
			t.Errorf("%s: %+v, %v", name, list, err)
		}
	}
	list, _ := f.svc.ListPolicies(f.ctx, f.reader, f.acme)
	if list[0].CanEdit || list[1].CanEdit {
		t.Error("a reader can edit")
	}
	if list, err := f.svc.ListPolicies(f.ctx, f.siteAdmin, f.acme); err != nil || len(list) != 3 || list[0].Scope != ScopeOrganization || list[1].Scope != ScopeSite {
		t.Errorf("site admin sees %+v, %v", list, err)
	}
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeSite, TargetID: f.branch, NTPServers: "branch.example"})
	if list, err := f.svc.ListPolicies(f.ctx, f.siteAdmin, f.acme); err != nil || len(list) != 3 {
		t.Errorf("site admin sees another site's policy: %+v, %v", list, err)
	}
	if _, err := f.svc.ListPolicies(f.ctx, f.globexAdmin, f.acme); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("list another organization's: %v", err)
	}

	// Change, switch off, delete.
	off := false
	u, err := f.svc.UpdatePolicy(f.ctx, f.siteAdmin, s.ID, PolicyInput{NTPServers: "new.example", Enabled: &off})
	if err != nil || u.NTPServers != "new.example" || u.Enabled || u.Scope != ScopeSite {
		t.Fatalf("update: %+v, %v", u, err)
	}
	if _, err := f.svc.UpdatePolicy(f.ctx, f.siteAdmin, s.ID, PolicyInput{}); err == nil {
		t.Error("an empty policy was accepted")
	}
	if _, err := f.svc.UpdatePolicy(f.ctx, f.reader, s.ID, PolicyInput{NTPServers: "x.example"}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("update as reader: %v", err)
	}
	if err := f.svc.DeletePolicy(f.ctx, f.siteAdmin, s.ID); err != nil {
		t.Fatal(err)
	}
	if err := f.svc.DeletePolicy(f.ctx, f.siteAdmin, s.ID); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("delete twice: %v", err)
	}
	// Every change is in the audit log.
	for action, want := range map[string]int{AuditPolicyCreate: 4, AuditPolicyUpdate: 1, AuditPolicyDelete: 1} {
		if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, action); n != want {
			t.Errorf("%s: %d audit rows, want %d", action, n, want)
		}
	}
}

func TestPolicyValidation(t *testing.T) {
	f := newFixture(t)
	for name, in := range map[string]PolicyInput{
		"nothing":        {Scope: ScopeOrganization, TargetID: f.acme},
		"bad server":     {Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "a;b"},
		"too many":       {Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "a b c d e f g h i"},
		"bad win zone":   {Scope: ScopeOrganization, TargetID: f.acme, WindowsTimezone: "A;B"},
		"bad linux zone": {Scope: ScopeOrganization, TargetID: f.acme, LinuxTimezone: "../x"},
		"bad scope":      {Scope: "planet", TargetID: f.acme, NTPServers: "a.example"},
		"confirm alone":  {Scope: ScopeOrganization, TargetID: f.acme, WindowsTimezone: "UTC", AllowDomain: true},
	} {
		if _, err := f.svc.CreatePolicy(f.ctx, f.orgAdmin, in); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	if n := f.count(`SELECT count(*) FROM ntp_policies`); n != 0 {
		t.Errorf("%d policies", n)
	}
}

// The most specific enabled policy covers a computer.
func TestFleetPrecedenceAndState(t *testing.T) {
	f := newFixture(t)
	win := f.device(f.acme, f.hq, "WIN-1", "windows", true)
	grouped := f.device(f.acme, f.hq, "WIN-2", "windows", true)
	f.exec(`UPDATE devices SET device_group_id = $2 WHERE id = $1`, grouped, f.group)
	lin := f.device(f.acme, f.branch, "lin-1", "linux", true)
	pinned := f.device(f.acme, f.branch, "lin-2", "linux", true)
	other := f.device(f.globex, f.plant, "OTHER", "windows", true)
	f.winStatus(win, "UTC", "time.windows.com,0x9", map[string]any{})
	f.winStatus(grouped, "Pacific Standard Time", "hq.example,0x9", map[string]any{})
	f.winStatus(other, "UTC", "x", map[string]any{})
	f.linStatus(lin, LinuxStatus{OK: true, Daemon: "chrony", Timezone: "UTC", Managed: []string{"org.example"}}, time.Minute)

	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "org.example", WindowsTimezone: "UTC", LinuxTimezone: "UTC"})
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeSite, TargetID: f.hq, NTPServers: "hq.example", WindowsTimezone: "Pacific Standard Time"})
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeGroup, TargetID: f.group, NTPServers: "hq.example", WindowsTimezone: "Pacific Standard Time"})
	pd := f.policy(f.orgAdmin, PolicyInput{Scope: ScopeDevice, TargetID: pinned, NTPServers: "pinned.example", LinuxTimezone: "Europe/Berlin"})

	fl, err := f.svc.Fleet(f.ctx, f.orgAdmin, Scope{OrganizationID: f.acme})
	if err != nil || len(fl.Devices) != 4 {
		t.Fatalf("%+v %v", fl, err)
	}
	by := map[string]FleetDevice{}
	for _, d := range fl.Devices {
		by[d.Name] = d
	}
	if d := by["WIN-1"]; d.Policy != ScopeSite || d.Verdict.Status != StatusDrift || !d.Verdict.NeedServers || !d.Verdict.NeedZone || d.State.OffsetMs == nil || *d.State.OffsetMs != 12.5 {
		t.Errorf("WIN-1: %+v", d)
	}
	if d := by["WIN-2"]; d.Policy != ScopeGroup || d.Verdict.Status != StatusOK || d.GroupName != "Servers" || d.SiteName != "HQ" {
		t.Errorf("WIN-2: %+v", d)
	}
	if d := by["lin-1"]; d.Policy != ScopeOrganization || d.Verdict.Status != StatusOK || d.State.Service != "chrony" {
		t.Errorf("lin-1: %+v", d)
	}
	if d := by["lin-2"]; d.Policy != ScopeDevice || d.Verdict.Status != StatusUnknown || d.State.Known {
		t.Errorf("lin-2: %+v", d)
	}
	if fl.Counts[StatusOK] != 2 || fl.Counts[StatusDrift] != 1 || fl.Counts[StatusUnknown] != 1 {
		t.Errorf("counts %v", fl.Counts)
	}
	// A policy that is off covers nothing; the broader one does.
	off := false
	if _, err := f.svc.UpdatePolicy(f.ctx, f.orgAdmin, pd.ID, PolicyInput{NTPServers: "pinned.example", Enabled: &off}); err != nil {
		t.Fatal(err)
	}
	one, err := f.svc.Device(f.ctx, f.orgAdmin, pinned)
	if err != nil || one.Policy != ScopeOrganization || one.PolicyServers != "org.example" || one.PolicyTimezone != "UTC" {
		t.Errorf("device: %+v %v", one, err)
	}

	// Who sees what.
	hq, _ := f.svc.Fleet(f.ctx, f.siteAdmin, Scope{SiteID: f.hq})
	if len(hq.Devices) != 2 {
		t.Errorf("site admin: %d computers", len(hq.Devices))
	}
	if all, err := f.svc.Fleet(f.ctx, f.siteAdmin, Scope{}); err != nil || len(all.Devices) != 2 {
		t.Errorf("site admin, no scope: %v %v", all, err)
	}
	if _, err := f.svc.Fleet(f.ctx, f.globexAdmin, Scope{OrganizationID: f.acme}); !errors.Is(err, apperr.ErrForbidden) {
		t.Errorf("another organization's fleet: %v", err)
	}
	if _, err := f.svc.Device(f.ctx, f.globexAdmin, win); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another organization's device: %v", err)
	}
	if g, err := f.svc.Fleet(f.ctx, f.orgAdmin, Scope{GroupID: f.group}); err != nil || len(g.Devices) != 1 || g.Devices[0].Name != "WIN-2" {
		t.Errorf("group: %+v %v", g, err)
	}
}

func TestRefusalsShowInTheFleet(t *testing.T) {
	f := newFixture(t)
	d := f.device(f.acme, f.hq, "WIN-1", "windows", true)
	f.exec(`INSERT INTO device_clock_skew (device_id, refusals, first_at, last_at, last_skew_seconds) VALUES ($1, 9, $2, $3, -4000)`, d, f.clock.Add(-time.Hour), f.clock.Add(-time.Minute))
	fl, err := f.svc.Fleet(f.ctx, f.orgAdmin, Scope{OrganizationID: f.acme})
	if err != nil || fl.Devices[0].Skew == nil || fl.Devices[0].Skew.Refusals != 9 || fl.Devices[0].Skew.Seconds != -4000 || fl.Counts["clock_refused"] != 1 {
		t.Fatalf("%+v %v", fl, err)
	}
}

func TestSweepBringsWindowsBack(t *testing.T) {
	f := newFixture(t)
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "a.example b.example", WindowsTimezone: "Eastern Standard Time"})
	plain := f.device(f.acme, f.hq, "PLAIN", "windows", true)
	member := f.device(f.acme, f.hq, "MEMBER", "windows", true)
	pdc := f.device(f.acme, f.hq, "PDC", "windows", true)
	off := f.device(f.acme, f.hq, "OFFLINE", "windows", false)
	fresh := f.device(f.acme, f.hq, "FRESH", "windows", true)
	good := f.device(f.acme, f.hq, "GOOD", "windows", true)
	f.winStatus(plain, "UTC", "time.windows.com,0x9", map[string]any{})
	f.winStatus(member, "UTC", "time.windows.com", map[string]any{"joined": true, "role": 3})
	f.winStatus(pdc, "Eastern Standard Time", "time.windows.com", map[string]any{"joined": true, "role": 5, "isPdc": true})
	f.winStatus(off, "UTC", "x", map[string]any{})
	f.winStatus(good, "Eastern Standard Time", "a.example,0x9 b.example,0x9", map[string]any{})
	_ = fresh // no snapshot yet

	n, err := f.svc.Sweep(f.ctx)
	if err != nil {
		t.Fatal(err)
	}
	f.flush()
	// plain: zone and servers (+ a read), member: zone only (+ a read), pdc: servers (+ a read), fresh: a read.
	if n != 4 {
		t.Errorf("started for %d computers", n)
	}
	got := map[uuid.UUID][]string{}
	srv := map[uuid.UUID]map[string]any{}
	for _, w := range f.run.winmod {
		got[w.DeviceID] = append(got[w.DeviceID], w.Action)
		var p map[string]any
		_ = json.Unmarshal(w.Params, &p)
		if w.Action == "ntp.set_ntp_server" {
			srv[w.DeviceID] = p
		}
		if !w.Automatic && w.Action == "ntp.status" {
			t.Errorf("a read the sweep did not mark automatic: %+v", w)
		}
	}
	if !slices.Equal(got[plain], []string{"ntp.set_timezone", "ntp.set_ntp_server", "ntp.status"}) {
		t.Errorf("plain: %v", got[plain])
	}
	if !slices.Equal(got[member], []string{"ntp.set_timezone", "ntp.status"}) {
		t.Errorf("a domain member must keep its source: %v", got[member])
	}
	if !slices.Equal(got[pdc], []string{"ntp.set_ntp_server", "ntp.status"}) {
		t.Errorf("pdc: %v", got[pdc])
	}
	if !slices.Equal(got[fresh], []string{"ntp.status"}) || len(got[off]) != 0 || len(got[good]) != 0 {
		t.Errorf("fresh %v, offline %v, good %v", got[fresh], got[off], got[good])
	}
	if p := srv[plain]; p["server"] != "a.example,0x9 b.example,0x9" || p["syncType"] != "NTP" || p["confirmDomain"] != false {
		t.Errorf("parameters: %v", p)
	}
	if a, _ := f.state(plain); a != 1 {
		t.Errorf("attempts %d", a)
	}

	// The backoff: nothing new within the hour.
	f.run.reset()
	if n, _ := f.svc.Sweep(f.ctx); n != 1 { // fresh has no snapshot and no attempt noted: read again
		t.Errorf("second sweep started %d", n)
	}
	if slices.Contains(f.run.actions(), "ntp.set_timezone") {
		t.Errorf("tried again inside the backoff: %v", f.run.actions())
	}
	// After it, again, until MaxAttempts.
	for i := 2; i <= MaxAttempts; i++ {
		f.clock = f.clock.Add(Backoff + time.Minute)
		f.exec(`UPDATE devices SET agent_online_until = $1 WHERE id <> $2`, f.clock.Add(time.Hour), off)
		f.run.reset()
		if _, err := f.svc.Sweep(f.ctx); err != nil {
			t.Fatal(err)
		}
		if !slices.Contains(f.run.actions(), "ntp.set_timezone") {
			t.Fatalf("attempt %d did not run: %v", i, f.run.actions())
		}
	}
	f.clock = f.clock.Add(Backoff + time.Minute)
	f.exec(`UPDATE devices SET agent_online_until = $1 WHERE id <> $2`, f.clock.Add(time.Hour), off)
	f.run.reset()
	_, _ = f.svc.Sweep(f.ctx)
	if slices.Contains(f.run.actions(), "ntp.set_timezone") {
		a, note := f.state(plain)
		t.Errorf("went on past %d attempts: %v (plain: %d %q)", MaxAttempts, f.run.actions(), a, note)
	}
	fl, _ := f.svc.Fleet(f.ctx, f.orgAdmin, Scope{DeviceID: plain})
	if fl.Devices[0].Verdict.Status != StatusFailing || fl.Devices[0].Attempts != MaxAttempts {
		t.Errorf("plain after the attempts: %+v", fl.Devices[0])
	}
	// The apply button starts over, whatever the count; an attempt that comes right clears it.
	f.run.reset()
	res, err := f.svc.Apply(f.ctx, f.orgAdmin, Scope{DeviceID: plain})
	if err != nil || res.Started != 1 || !slices.Contains(f.run.actions(), "ntp.set_ntp_server") {
		t.Fatalf("apply: %+v %v %v", res, err, f.run.actions())
	}
	f.winStatus(plain, "Eastern Standard Time", "a.example b.example", map[string]any{})
	f.clock = f.clock.Add(time.Minute)
	_, _ = f.svc.Sweep(f.ctx)
	if a, note := f.state(plain); a != 0 || note != "" {
		t.Errorf("after it came right: %d %q", a, note)
	}
}

func TestDomainMemberWithConfirmedPolicy(t *testing.T) {
	f := newFixture(t)
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "a.example", AllowDomain: true})
	member := f.device(f.acme, f.hq, "MEMBER", "windows", true)
	f.winStatus(member, "UTC", "DC01.corp.example", map[string]any{"joined": true, "role": 3})
	if _, err := f.svc.Sweep(f.ctx); err != nil {
		t.Fatal(err)
	}
	var found bool
	for _, w := range f.run.winmod {
		if w.Action == "ntp.set_ntp_server" {
			found = true
			var p map[string]any
			_ = json.Unmarshal(w.Params, &p)
			if p["confirmDomain"] != true {
				t.Errorf("the confirmation was not sent: %v", p)
			}
		}
	}
	if !found {
		t.Errorf("a confirmed policy did not set the source: %v", f.run.actions())
	}
}

func TestSweepAndLinux(t *testing.T) {
	f := newFixture(t)
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "a.example", LinuxTimezone: "Europe/Berlin"})
	drift := f.device(f.acme, f.branch, "drift", "linux", true)
	same := f.device(f.acme, f.branch, "same", "linux", true)
	old := f.device(f.acme, f.branch, "old", "linux", true)
	nosvc := f.device(f.acme, f.branch, "nosvc", "linux", true)
	unread := f.device(f.acme, f.branch, "unread", "linux", true)
	f.linStatus(drift, LinuxStatus{OK: true, Daemon: "chrony", Timezone: "UTC"}, time.Minute)
	f.linStatus(same, LinuxStatus{OK: true, Daemon: "timesyncd", Timezone: "Europe/Berlin", Managed: []string{"a.example"}}, time.Minute)
	f.linStatus(old, LinuxStatus{OK: true, Daemon: "timesyncd", Timezone: "Europe/Berlin", Managed: []string{"a.example"}}, 2*time.Hour)
	f.linStatus(nosvc, LinuxStatus{OK: true, Daemon: "none", Timezone: "Europe/Berlin"}, time.Minute)
	_ = unread

	if _, err := f.svc.Sweep(f.ctx); err != nil {
		t.Fatal(err)
	}
	args := map[uuid.UUID][]string{}
	for i, j := range f.run.native {
		if j.Kind != jobs.KindLinuxNTP || j.Shell != "bash" || j.Platform != "linux" || j.Body == "" {
			t.Errorf("job: %+v", j)
		}
		args[f.run.devices[i]] = append(args[f.run.devices[i]], strings.Join(j.Args, "|"))
	}
	if !slices.Equal(args[drift], []string{"apply|a.example|Europe/Berlin"}) {
		t.Errorf("drift: %v", args[drift])
	}
	if !slices.Equal(args[old], []string{"status||"}) || !slices.Equal(args[unread], []string{"status||"}) {
		t.Errorf("old: %v, unread: %v", args[old], args[unread])
	}
	if len(args[same]) != 0 {
		t.Errorf("a computer in step was touched: %v", args[same])
	}
	if len(args[nosvc]) != 0 {
		t.Errorf("a computer with no time service was set: %v", args[nosvc])
	}
	fl, _ := f.svc.Fleet(f.ctx, f.orgAdmin, Scope{DeviceID: nosvc})
	if v := fl.Devices[0].Verdict; v.Status != StatusBlocked || v.Skip != SkipUnsupported {
		t.Errorf("nosvc: %+v", v)
	}
}

// The hourly read of Windows computers, which alerts need, is the sweep's: a computer with no policy is read when its report is an
// hour old, and only a Windows one.
func TestSweepReadsWindowsHourlyWithoutAPolicy(t *testing.T) {
	f := newFixture(t)
	old := f.device(f.acme, f.hq, "OLD", "windows", true)
	fresh := f.device(f.acme, f.hq, "FRESH", "windows", true)
	never := f.device(f.acme, f.hq, "NEVER", "windows", true)
	off := f.device(f.acme, f.hq, "OFFLINE", "windows", false)
	lin := f.device(f.acme, f.branch, "lin", "linux", true)
	f.winStatus(old, "UTC", "x", map[string]any{})
	f.winStatus(fresh, "UTC", "x", map[string]any{})
	f.winStatus(off, "UTC", "x", map[string]any{})
	f.exec(`UPDATE windows_module_snapshots SET taken_at = now() - interval '90 minutes' WHERE device_id = ANY($1)`, []uuid.UUID{old, off})
	f.clock = time.Now()
	n, err := f.svc.Sweep(f.ctx)
	if err != nil || n != 2 {
		t.Fatalf("started %d, %v (%v)", n, err, f.run.actions())
	}
	got := map[uuid.UUID]int{}
	for _, w := range f.run.winmod {
		got[w.DeviceID]++
		if w.Action != "ntp.status" || !w.Automatic {
			t.Errorf("%+v", w)
		}
	}
	if got[old] != 1 || got[never] != 1 || got[fresh] != 0 || got[off] != 0 || len(f.run.native) != 0 {
		t.Errorf("reads: old %d never %d fresh %d offline %d, native %d (linux %v)", got[old], got[never], got[fresh], got[off], len(f.run.native), lin)
	}
}

func TestApplyAndReadByScope(t *testing.T) {
	f := newFixture(t)
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, WindowsTimezone: "UTC", LinuxTimezone: "UTC"})
	hq := f.device(f.acme, f.hq, "HQ-WIN", "windows", true)
	br := f.device(f.acme, f.branch, "BR-LIN", "linux", true)
	f.device(f.acme, f.branch, "BR-OFF", "linux", false)
	f.winStatus(hq, "Pacific Standard Time", "", map[string]any{})
	f.linStatus(br, LinuxStatus{OK: true, Daemon: "chrony", Timezone: "Asia/Tokyo"}, 5*time.Minute)

	if _, err := f.svc.Apply(f.ctx, f.orgAdmin, Scope{}); err == nil {
		t.Error("apply with no scope")
	}
	res, err := f.svc.Apply(f.ctx, f.orgAdmin, Scope{OrganizationID: f.acme})
	if err != nil || res.Started != 2 || res.Computers != 3 || res.Skipped["offline"] != 1 {
		t.Fatalf("%+v %v", res, err)
	}
	// A site administrator can apply only at their own site; the rest is counted, not done.
	f.run.reset()
	res, err = f.svc.Apply(f.ctx, f.siteAdmin, Scope{OrganizationID: f.acme})
	if err != nil || res.Started != 1 || !slices.Contains(f.run.actions(), "ntp.set_timezone") || len(f.run.native) != 0 {
		t.Fatalf("site admin: %+v %v", res, err)
	}
	f.run.reset()
	if res, err := f.svc.Apply(f.ctx, f.reader, Scope{OrganizationID: f.acme}); err != nil || res.Started != 0 || res.Skipped["not_allowed"] != 3 {
		t.Fatalf("reader: %+v %v", res, err)
	}
	if res, err := f.svc.Apply(f.ctx, f.globexAdmin, Scope{OrganizationID: f.acme}); err != nil || res.Computers != 0 {
		t.Fatalf("another organization: %+v %v", res, err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, AuditApply); n != 3 {
		t.Errorf("%d audit rows", n)
	}

	f.run.reset()
	rd, err := f.svc.Read(f.ctx, f.orgAdmin, Scope{SiteID: f.branch})
	if err != nil || rd.Started != 1 || rd.Skipped["offline"] != 1 || len(f.run.native) != 1 || f.run.native[0].Args[0] != "status" {
		t.Fatalf("read: %+v %v", rd, err)
	}
	// A computer read a moment ago is not asked again.
	f.linStatus(br, LinuxStatus{OK: true, Daemon: "chrony", Timezone: "Asia/Tokyo"}, 10*time.Second)
	f.run.reset()
	if rd, _ := f.svc.Read(f.ctx, f.orgAdmin, Scope{SiteID: f.branch}); rd.Started != 0 || rd.Skipped["fresh"] != 1 || len(f.run.native) != 0 {
		t.Errorf("a fresh report was read again: %+v", rd)
	}
	f.run.reset()
	f.exec(`UPDATE windows_module_snapshots SET taken_at = taken_at - interval '1 hour'`)
	f.linStatus(br, LinuxStatus{OK: true, Daemon: "chrony", Timezone: "Asia/Tokyo"}, time.Hour)
	f.run.err = errors.New("no")
	if rd, _ := f.svc.Read(f.ctx, f.orgAdmin, Scope{OrganizationID: f.acme}); rd.Started != 0 || rd.Skipped["refused"] != 2 {
		t.Errorf("refused reads: %+v", rd)
	}
}

func TestLinuxDirect(t *testing.T) {
	f := newFixture(t)
	lin := f.device(f.acme, f.hq, "lin", "linux", true)
	win := f.device(f.acme, f.hq, "win", "windows", true)
	j, err := f.svc.SetLinux(f.ctx, f.siteAdmin, lin, "A.example b.example", "Europe/Berlin")
	if err != nil || j == nil || strings.Join(f.run.native[0].Args, "|") != "apply|a.example b.example|Europe/Berlin" || f.run.native[0].Perm != rbac.PermDeviceConfigure {
		t.Fatalf("%+v %v %+v", j, err, f.run.native)
	}
	for name, c := range map[string]struct {
		who     access.Caller
		id      uuid.UUID
		servers string
		zone    string
	}{
		"windows":    {f.siteAdmin, win, "a.example", ""},
		"reader":     {f.reader, lin, "a.example", ""},
		"other site": {f.branchAdmin, lin, "a.example", ""},
		"bad server": {f.siteAdmin, lin, "a;b", ""},
		"bad zone":   {f.siteAdmin, lin, "", "../x"},
		"nothing":    {f.siteAdmin, lin, "", ""},
	} {
		if _, err := f.svc.SetLinux(f.ctx, c.who, c.id, c.servers, c.zone); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	f.run.reset()
	if _, err := f.svc.ReadLinux(f.ctx, f.reader, lin); err != nil || f.run.native[0].Args[0] != "status" || f.run.native[0].Perm != rbac.PermDeviceView {
		t.Errorf("read: %v %+v", err, f.run.native)
	}
	if _, err := f.svc.ReadLinux(f.ctx, f.reader, win); err == nil {
		t.Error("read a Windows computer as Linux")
	}
	if _, err := f.svc.ReadLinux(f.ctx, f.branchAdmin, lin); !errors.Is(err, apperr.ErrNotFound) {
		t.Errorf("another site: %v", err)
	}
}

func (f *fixture) record(device uuid.UUID, action, out string, started time.Time) error {
	payload, _ := json.Marshal(linuxPayload{Action: action})
	return f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.record(f.ctx, tx, jobs.NativeResult{Device: device, StartedAt: started, Payload: payload, Stdout: out})
	})
}

func TestRecordLinuxResult(t *testing.T) {
	f := newFixture(t)
	lin := f.device(f.acme, f.hq, "lin", "linux", true)
	ok := func(action, tz string) string {
		return "log\n" + ResultPrefix + `{"ok":true,"action":"` + action + `","daemon":"chrony","timezone":"` + tz + `","managedServers":["a.example"],"changed":[]}` + "\n"
	}
	at := f.clock
	if err := f.record(lin, "status", ok("status", "UTC"), at); err != nil {
		t.Fatal(err)
	}
	d, err := f.svc.Device(f.ctx, f.orgAdmin, lin)
	if err != nil || !d.State.Known || d.State.Timezone != "UTC" || d.State.Service != "chrony" || d.State.TakenAt == nil {
		t.Fatalf("%+v %v", d, err)
	}
	// An older run does not replace a newer one.
	if err := f.record(lin, "status", ok("status", "Asia/Tokyo"), at.Add(-time.Minute)); err != nil {
		t.Fatal(err)
	}
	if d, _ := f.svc.Device(f.ctx, f.orgAdmin, lin); d.State.Timezone != "UTC" {
		t.Errorf("an older run won: %q", d.State.Timezone)
	}
	if err := f.record(lin, "apply", ok("apply", "Europe/Berlin"), at.Add(time.Minute)); err != nil {
		t.Fatal(err)
	}
	if d, _ := f.svc.Device(f.ctx, f.orgAdmin, lin); d.State.Timezone != "Europe/Berlin" {
		t.Errorf("a newer run did not win: %q", d.State.Timezone)
	}
	// Refused by the script: the run fails with its reason and the note says so.
	refused := ResultPrefix + `{"ok":false,"action":"apply","code":"unsupported_time_service","error":"no chrony here","daemon":"none","timezone":"UTC"}` + "\n"
	err = f.record(lin, "apply", refused, at.Add(2*time.Minute))
	var rr jobs.RefusedResult
	if !errors.As(err, &rr) || !strings.Contains(string(rr), "unsupported_time_service") {
		t.Fatalf("refusal: %v", err)
	}
	// RefusedResult aborts the transaction in the real flow; here the note was written before it returned, in a
	// transaction that rolled back, so only the sweep's own notes are checked below.
	for name, out := range map[string]string{"no result": "nothing", "another action": ok("status", "UTC")} {
		if err := f.record(lin, "apply", out, at); !errors.As(err, &rr) {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestOnlyEnrolledComputersOfTheirPlatform(t *testing.T) {
	f := newFixture(t)
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, WindowsTimezone: "UTC"})
	f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform) VALUES ($1, $2, 'mac', 'mac', 'macos') RETURNING id`, f.acme, f.hq)
	f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform) VALUES ($1, $2, 'unenrolled', 'u', 'windows') RETURNING id`, f.acme, f.hq)
	fl, err := f.svc.Fleet(f.ctx, f.orgAdmin, Scope{OrganizationID: f.acme})
	if err != nil || len(fl.Devices) != 0 {
		t.Fatalf("%+v %v", fl, err)
	}
	if n, err := f.svc.Sweep(f.ctx); err != nil || n != 0 {
		t.Errorf("sweep: %d %v", n, err)
	}
}

// The read that follows an apply must not be queued beside the apply jobs, where it can report the old state (the
// rc.41 proof: the tab said "Differs" for 45 minutes after Apply now). It starts when their results are recorded.
func TestReadAfterApplyWaitsForTheApplyRuns(t *testing.T) {
	f := newFixture(t)
	f.policy(f.orgAdmin, PolicyInput{Scope: ScopeOrganization, TargetID: f.acme, NTPServers: "a.example", WindowsTimezone: "Eastern Standard Time"})
	d := f.device(f.acme, f.hq, "W", "windows", true)
	f.winStatus(d, "UTC", "time.windows.com,0x9", map[string]any{})
	f.busy = true
	f.svc.sleep = func(time.Duration) <-chan time.Time { f.busy = false; return time.After(0) }
	res, err := f.svc.Apply(f.ctx, f.orgAdmin, Scope{DeviceID: d})
	if err != nil || res.Started != 1 {
		t.Fatalf("%+v %v", res, err)
	}
	if got := f.run.actions(); !slices.Equal(got, []string{"ntp.set_timezone", "ntp.set_ntp_server"}) {
		t.Fatalf("queued beside the apply jobs: %v", got)
	}
	f.flush()
	if got := f.run.actions(); !slices.Equal(got, []string{"ntp.set_timezone", "ntp.set_ntp_server", "ntp.status"}) {
		t.Fatalf("after the apply runs finished: %v", got)
	}
}
