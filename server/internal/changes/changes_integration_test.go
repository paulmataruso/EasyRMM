//go:build integration

package changes

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	"github.com/paulmataruso/easyrmm/server/internal/auth"
	"github.com/paulmataruso/easyrmm/server/internal/database"
	"github.com/paulmataruso/easyrmm/server/internal/jobkeys"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/testdb"
)

// testKind stands for a module's job kind: the test registers its recorder, which reads "opId=<id> state=<state>".
const testKind = jobs.KindLinuxFirewall

type fixture struct {
	t      *testing.T
	ctx    context.Context
	db     *database.DB
	jobs   *jobs.Service
	svc    *Service
	acme   uuid.UUID
	hq     uuid.UUID
	globex uuid.UUID
	plant  uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.svc = New(inst.DB, f.jobs, logger, log)
	f.jobs.RegisterNative(testKind, f.record)
	f.svc.RegisterWrites(testKind, "write")
	for _, m := range []string{"firewall_policy", "linux_ssh"} {
		f.svc.RegisterModule(Module{
			Name: m, Perm: rbac.PermDeviceHarden,
			Keep:   func(c Change) jobs.NativeJob { return nativeJob("keep", c.ID) },
			Revert: func(c Change) jobs.NativeJob { return nativeJob("revert", c.ID) },
			Status: func(c Change) jobs.NativeJob { return nativeJob("status", c.ID) },
		})
	}
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.globex = f.id(`INSERT INTO organizations (name) VALUES ('Globex') RETURNING id`)
	f.plant = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Plant') RETURNING id`, f.globex)
	return f
}

func nativeJob(verb string, op uuid.UUID) jobs.NativeJob {
	return jobs.NativeJob{
		Kind: testKind, Name: "change " + verb, Shell: agentproto.ShellBash, Body: "true", Args: []string{verb, op.String()},
		Timeout: 60, Payload: json.RawMessage(`{"opId":"` + op.String() + `","verb":"` + verb + `"}`),
		Perm: rbac.PermDeviceHarden, Verb: "change this computer", Platform: "linux", AuditAction: "device.change.test",
	}
}

// record reads the host's word from a result and settles the change with it.
func (f *fixture) record(ctx context.Context, tx pgx.Tx, r jobs.NativeResult) error {
	var p struct{ OpID uuid.UUID }
	if err := json.Unmarshal(r.Payload, &p); err != nil {
		return err
	}
	state := strings.TrimSpace(strings.TrimPrefix(r.Stdout, "state="))
	return f.svc.Settle(ctx, tx, p.OpID, HostRecord{State: state})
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

func (f *fixture) exec(sql string, args ...any) {
	f.t.Helper()
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, sql, args...)
		return err
	}); err != nil {
		f.t.Fatal(err)
	}
}

func (f *fixture) str(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, sql, args...).Scan(&s)
	}); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func (f *fixture) user(email string, as ...rbac.Assignment) access.Caller {
	f.t.Helper()
	id := f.id(`INSERT INTO users (email, display_name) VALUES ($1, $1) RETURNING id`, email)
	for _, a := range as {
		var org, site *uuid.UUID
		if a.OrganizationID != uuid.Nil {
			org = &a.OrganizationID
		}
		if a.SiteID != uuid.Nil {
			site = &a.SiteID
		}
		f.exec(`INSERT INTO role_assignments (user_id, role, organization_id, site_id) VALUES ($1, $2, $3, $4)`, id, string(a.Role), org, site)
	}
	p, err := rbac.NewPrincipal(id, as)
	if err != nil {
		f.t.Fatal(err)
	}
	return access.User(p, auth.DataScope(p), audit.Actor{Type: audit.ActorUser, ID: id, Label: email})
}

func (f *fixture) device(site uuid.UUID, name string) uuid.UUID {
	f.t.Helper()
	org := uuid.MustParse(f.str(`SELECT organization_id::text FROM sites WHERE id = $1`, site))
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ($1, $2, $3, $3, 'linux', $4, now(), now()) RETURNING id`, org, site, name, key)
}

// finish runs a job on a device to its result, as the agent does.
func (f *fixture) finish(c access.Caller, j *jobs.Job, device uuid.UUID, stdout string) {
	f.t.Helper()
	got, err := f.jobs.GetJob(f.ctx, c, j.ID)
	if err != nil {
		f.t.Fatal(err)
	}
	var run uuid.UUID
	for _, r := range got.Runs {
		if r.DeviceID == device {
			run = r.ID
		}
	}
	if _, err := f.jobs.Start(f.ctx, device, run); err != nil {
		f.t.Fatal(err)
	}
	zero := 0
	if err := f.jobs.Result(f.ctx, device, run, agentproto.ResultRequest{Status: jobs.StatusSucceeded, ExitCode: &zero, Stdout: stdout}); err != nil {
		f.t.Fatal(err)
	}
}

// apply starts a job that opens a change.
func (f *fixture) apply(c access.Caller, device uuid.UUID, module string, op uuid.UUID, mod func(*jobs.ChangeRef)) (*jobs.Job, error) {
	ref := &jobs.ChangeRef{OpID: op, Module: module, WindowSeconds: 600, SpecSha: "sha-1", Spec: json.RawMessage(`{"a":1}`)}
	if mod != nil {
		mod(ref)
	}
	in := nativeJob("apply", op)
	in.Change = ref
	return f.jobs.CreateNativeJob(f.ctx, c, device, in)
}

func wantCode(t *testing.T, err error, code string) {
	t.Helper()
	if e, ok := apperr.As(err); !ok || e.Code != code {
		t.Fatalf("want %s, got %v", code, err)
	}
}

func (f *fixture) status(op uuid.UUID) string {
	return f.str(`SELECT status FROM device_changes WHERE id = $1`, op)
}

// One open change per computer, across modules: a second change, a plain write of another module and hardening
// are refused; reads, other computers and the change's own keep are not.
func TestOneOpenChangePerComputer(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d1 := f.device(f.hq, "HQ-1")
	d2 := f.device(f.hq, "HQ-2")

	op1 := uuid.New()
	j, err := f.apply(admin, d1, "firewall_policy", op1, nil)
	if err != nil {
		t.Fatal(err)
	}
	if got := f.status(op1); got != StatusArmed {
		t.Fatalf("status %s", got)
	}
	f.finish(admin, j, d1, "state=armed")

	_, err = f.apply(admin, d1, "linux_ssh", uuid.New(), nil)
	wantCode(t, err, CodeRevertPending)
	in := nativeJob("write", uuid.New())
	in.Action = "write"
	_, err = f.jobs.CreateNativeJob(f.ctx, admin, d1, in)
	wantCode(t, err, CodeRevertPending)
	_, err = f.jobs.CreateHardeningJob(f.ctx, admin, jobs.HardeningInput{
		DeviceIDs: []uuid.UUID{d1}, Hardening: jobs.Hardening{Mode: jobs.HardeningApply, Modules: []string{"ssh"}},
	})
	wantCode(t, err, CodeRevertPending)
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE kind = 'hardening'`); n != "0" {
		t.Errorf("%s hardening jobs were made", n)
	}
	if n := f.str(`SELECT count(*)::text FROM device_changes WHERE device_id = $1`, d1); n != "1" {
		t.Errorf("%s change rows for the computer", n)
	}

	// A read, another computer, and the change's own jobs are not gated.
	in.Action = ""
	if _, err := f.jobs.CreateNativeJob(f.ctx, admin, d1, in); err != nil {
		t.Errorf("a read: %v", err)
	}
	if _, err := f.apply(admin, d2, "linux_ssh", uuid.New(), nil); err != nil {
		t.Errorf("another computer: %v", err)
	}
	if _, _, err := f.svc.Keep(f.ctx, admin, d1, op1); err != nil {
		t.Errorf("keep: %v", err)
	}

	// The database refuses a second open row whatever the code does.
	err = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		_, err := tx.Exec(f.ctx, `INSERT INTO device_changes (id, organization_id, site_id, device_id, module, kind, status)
			SELECT $1, organization_id, site_id, id, 'linux_ssh', 'manual', 'armed' FROM devices WHERE id = $2`, uuid.New(), d1)
		return err
	})
	if !database.IsUniqueViolation(err) {
		t.Errorf("a second armed row: %v", err)
	}

	// Once the host reports the change kept, writes pass again.
	_, _, _ = f.svc.Keep(f.ctx, admin, d1, op1)
	f.exec(`UPDATE device_changes SET status = 'kept', closed_at = now() WHERE id = $1`, op1)
	if _, err := f.jobs.CreateNativeJob(f.ctx, admin, d1, withAction(in, "write")); err != nil {
		t.Errorf("after the keep: %v", err)
	}
}

func withAction(in jobs.NativeJob, a string) jobs.NativeJob {
	in.Action = a
	return in
}

// A blocker (Hyper-V's open operations) refuses writes with its own code.
func TestBlocker(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	busy := true
	f.svc.AddBlocker(func(context.Context, pgx.Tx, uuid.UUID) error {
		if busy {
			return apperr.Conflict("busy_elsewhere", "Something else is still running on this computer.")
		}
		return nil
	})
	_, err := f.apply(admin, d, "linux_ssh", uuid.New(), nil)
	wantCode(t, err, "busy_elsewhere")
	busy = false
	if _, err := f.apply(admin, d, "linux_ssh", uuid.New(), nil); err != nil {
		t.Fatal(err)
	}
}

// An apply needs a preview of the same specification made in the last 15 minutes; an operation ID is used once.
func TestPreviewRequired(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	need := func(r *jobs.ChangeRef) { r.NeedPreview = true }
	op := uuid.New()

	_, err := f.apply(admin, d, "firewall_policy", op, need)
	wantCode(t, err, CodePreviewRequired)
	if err := f.svc.Preview(f.ctx, viewer, d, "firewall_policy", op, "sha-1", nil, json.RawMessage(`{"rules":3}`)); err == nil {
		t.Error("a viewer may not preview")
	}
	if err := f.svc.Preview(f.ctx, admin, d, "firewall_policy", op, "sha-2", nil, json.RawMessage(`{"rules":3}`)); err != nil {
		t.Fatal(err)
	}
	_, err = f.apply(admin, d, "firewall_policy", op, need) // spec sha-1 against a preview of sha-2
	wantCode(t, err, CodePreviewRequired)
	if err := f.svc.Preview(f.ctx, admin, d, "firewall_policy", op, "sha-1", nil, json.RawMessage(`{"rules":3}`)); err != nil {
		t.Fatal(err)
	}
	f.exec(`UPDATE device_changes SET previewed_at = now() - interval '16 minutes' WHERE id = $1`, op)
	_, err = f.apply(admin, d, "firewall_policy", op, need)
	wantCode(t, err, CodePreviewRequired)
	if err := f.svc.Preview(f.ctx, admin, d, "firewall_policy", op, "sha-1", nil, json.RawMessage(`{"rules":3}`)); err != nil {
		t.Fatal(err)
	}
	if got := f.status(op); got != StatusPreviewed {
		t.Fatalf("status %s", got)
	}
	if _, err := f.apply(admin, d, "firewall_policy", op, need); err != nil {
		t.Fatal(err)
	}
	if got := f.status(op); got != StatusArmed {
		t.Fatalf("status %s", got)
	}
	// The ID is used up: neither a second apply nor a preview takes it.
	_, err = f.apply(admin, f.device(f.hq, "HQ-3"), "linux_ssh", op, nil)
	wantCode(t, err, "op_used")
	wantCode(t, f.svc.Preview(f.ctx, admin, d, "firewall_policy", op, "sha-1", nil, nil), "op_used")
	// A change nobody previewed cannot be opened when a preview is required, but a plain one can.
	_, err = f.apply(admin, f.device(f.hq, "HQ-2"), "firewall_policy", uuid.New(), need)
	wantCode(t, err, CodePreviewRequired)
	if n := f.str(`SELECT count(*)::text FROM device_changes WHERE status = 'previewed'`); n != "0" {
		t.Errorf("%s previews are left", n)
	}
}

// A keep that arrives after the host put the change back settles as already_reverted, and nothing more is sent.
func TestKeepAfterHostReverted(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	op := uuid.New()
	j, err := f.apply(admin, d, "linux_ssh", op, nil)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, j, d, "state=armed")

	if _, _, err := f.svc.Keep(f.ctx, viewer, d, op); err == nil {
		t.Fatal("a viewer may not keep")
	}
	ch, kj, err := f.svc.Keep(f.ctx, admin, d, op)
	if err != nil || kj == nil || ch.KeepJobID == nil || !ch.Open {
		t.Fatalf("keep: %+v %v %v", ch, kj, err)
	}
	f.finish(admin, kj, d, "state=already_reverted")
	ch, err = f.svc.Get(f.ctx, admin, d, op)
	if err != nil || ch.Status != StatusReverted || !ch.AlreadyReverted || ch.Open || ch.KeptAt != nil || ch.KeptBy != nil {
		t.Fatalf("after the late keep: %+v %v", ch, err)
	}
	// A closed change is answered with its outcome and sends no job.
	before := f.str(`SELECT count(*)::text FROM jobs`)
	ch, kj, err = f.svc.Keep(f.ctx, admin, d, op)
	if err != nil || kj != nil || ch.Status != StatusReverted {
		t.Fatalf("keep of a closed change: %+v %v %v", ch, kj, err)
	}
	if after := f.str(`SELECT count(*)::text FROM jobs`); after != before {
		t.Errorf("jobs %s -> %s", before, after)
	}
	// A late word cannot reopen it.
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.Settle(f.ctx, tx, op, HostRecord{State: HostKept})
	}); err != nil {
		t.Fatal(err)
	}
	if got := f.status(op); got != StatusReverted {
		t.Errorf("status %s", got)
	}
	// A result about a change the server never recorded fails the run.
	err = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.Settle(f.ctx, tx, uuid.New(), HostRecord{State: HostKept})
	})
	var refused jobs.RefusedResult
	if !errors.As(err, &refused) {
		t.Errorf("unknown change: %v", err)
	}
	err = f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return f.svc.Settle(f.ctx, tx, op, HostRecord{State: "bogus"})
	})
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindInvalid {
		t.Errorf("bogus state: %v", err)
	}
}

// Keep, then revert-now of a change, and the states the host can report.
func TestKeepRevertAndHostStates(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")

	op := uuid.New()
	j, _ := f.apply(admin, d, "linux_ssh", op, nil)
	f.finish(admin, j, d, "state=armed")
	_, kj, err := f.svc.Keep(f.ctx, admin, d, op)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, kj, d, "state=kept")
	ch, _ := f.svc.Get(f.ctx, admin, d, op)
	if ch.Status != StatusKept || ch.KeptAt == nil || ch.KeptBy == nil || ch.ClosedAt == nil {
		t.Fatalf("kept: %+v", ch)
	}

	op2 := uuid.New()
	j, err = f.apply(admin, d, "firewall_policy", op2, nil)
	if err != nil {
		t.Fatalf("a new change after a kept one: %v", err)
	}
	f.finish(admin, j, d, "state=armed")
	_, rj, err := f.svc.Revert(f.ctx, admin, d, op2)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, rj, d, "state=reverting")
	if got := f.status(op2); got != StatusReverting {
		t.Fatalf("status %s", got)
	}
	// While it reverts the computer stays closed to writes.
	_, err = f.apply(admin, d, "linux_ssh", uuid.New(), nil)
	wantCode(t, err, CodeRevertPending)
	_, sj, err := f.svc.Revert(f.ctx, admin, d, op2)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, sj, d, "state=reverted")
	if got := f.status(op2); got != StatusReverted {
		t.Fatalf("status %s", got)
	}
	// A refused apply and a failed revert close the change; the list shows newest first.
	op3 := uuid.New()
	j, _ = f.apply(admin, d, "linux_ssh", op3, nil)
	f.finish(admin, j, d, "state=refused")
	op4 := uuid.New()
	j, _ = f.apply(admin, d, "linux_ssh", op4, nil)
	f.finish(admin, j, d, "state=revert_failed")
	list, err := f.svc.List(f.ctx, admin, d)
	if err != nil || len(list) != 4 || list[0].ID != op4 || list[0].Status != StatusRevertFailed || list[1].Status != StatusRefused {
		t.Fatalf("list: %v %+v", err, list)
	}
	if err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error { return f.svc.MarkUndone(f.ctx, tx, op) }); err != nil {
		t.Fatal(err)
	}
	if got := f.status(op); got != StatusUndone {
		t.Errorf("status %s", got)
	}
}

// A round-trip change is kept by the server once the host reports it armed; a manual one waits for a person.
// A change past its check time is read from the host, once.
func TestRoundTripAutoKeepAndSettleWatcher(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d1 := f.device(f.hq, "HQ-1")
	d2 := f.device(f.hq, "HQ-2")

	rt := uuid.New()
	j, err := f.apply(admin, d1, "firewall_policy", rt, func(r *jobs.ChangeRef) { r.RoundTrip, r.WindowSeconds = true, 0 })
	if err != nil {
		t.Fatal(err)
	}
	if w := f.str(`SELECT window_seconds::text FROM device_changes WHERE id = $1`, rt); w != "180" {
		t.Errorf("a round-trip window is %s seconds", w)
	}
	manual := uuid.New()
	mj, _ := f.apply(admin, d2, "linux_ssh", manual, nil)

	f.svc.Process(f.ctx)
	if n := f.str(`SELECT count(*)::text FROM device_changes WHERE keep_job_id IS NOT NULL`); n != "0" {
		t.Fatalf("a keep job was sent before the host reported: %s", n)
	}
	f.finish(admin, j, d1, "state=armed")
	f.finish(admin, mj, d2, "state=armed")
	f.svc.Process(f.ctx)
	if f.str(`SELECT (keep_job_id IS NOT NULL)::text FROM device_changes WHERE id = $1`, rt) != "true" {
		t.Fatal("the round-trip change was not kept")
	}
	if f.str(`SELECT (keep_job_id IS NULL AND NOT keep_due)::text FROM device_changes WHERE id = $1`, manual) != "true" {
		t.Fatal("the manual change was sent a keep")
	}

	kj := uuid.MustParse(f.str(`SELECT keep_job_id::text FROM device_changes WHERE id = $1`, rt))
	f.svc.Process(f.ctx) // not again
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'change keep'`); n != "1" {
		t.Errorf("%s keep jobs", n)
	}
	f.finish(access.System("t"), &jobs.Job{ID: kj}, d1, "state=kept")
	if got := f.status(rt); got != StatusKept {
		t.Errorf("status %s", got)
	}
	if f.str(`SELECT (kept_by IS NULL)::text FROM device_changes WHERE id = $1`, rt) != "true" {
		t.Error("the server's own keep names a person")
	}

	// The settle watcher: past its time the host's record is read, and read again in minutes if the read does not land.
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'change status'`); n != "0" {
		t.Fatalf("%s status jobs too early", n)
	}
	f.exec(`UPDATE device_changes SET next_check_at = now() - interval '1 minute' WHERE id = $1`, manual)
	f.svc.Process(f.ctx)
	f.svc.Process(f.ctx)
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'change status'`); n != "1" {
		t.Fatalf("%s status jobs", n)
	}
	if f.str(`SELECT (next_check_at > now() + interval '4 minutes' AND next_check_at < now() + interval '6 minutes')::text FROM device_changes WHERE id = $1`, manual) != "true" {
		t.Error("a read that does not land is not tried again in five minutes")
	}
	sj := uuid.MustParse(f.str(`SELECT id::text FROM jobs WHERE script_name = 'change status'`))
	f.finish(access.System("t"), &jobs.Job{ID: sj}, d2, "state=reverted")
	if got := f.status(manual); got != StatusReverted {
		t.Errorf("status %s", got)
	}
	f.exec(`UPDATE device_changes SET next_check_at = now() - interval '1 minute'`)
	f.svc.Process(f.ctx)
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'change status'`); n != "1" {
		t.Errorf("a closed change was read again: %s", n)
	}
}

// Changes are seen and sent through the computer: another organization's people see nothing of them.
func TestTenantIsolation(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	outsider := f.user("globex@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.globex})
	d := f.device(f.hq, "HQ-1")
	op := uuid.New()
	if _, err := f.apply(admin, d, "linux_ssh", op, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.List(f.ctx, outsider, d); err == nil {
		t.Error("an outsider lists")
	}
	if _, err := f.svc.Get(f.ctx, outsider, d, op); err == nil {
		t.Error("an outsider reads")
	}
	if _, _, err := f.svc.Keep(f.ctx, outsider, d, op); err == nil {
		t.Error("an outsider keeps")
	}
	if _, _, err := f.svc.Revert(f.ctx, outsider, d, op); err == nil {
		t.Error("an outsider reverts")
	}
	// The database keeps them apart too, with no help from the code.
	if err := f.db.ReadTx(f.ctx, outsider.Scope, func(tx pgx.Tx) error {
		var n int
		if err := tx.QueryRow(f.ctx, `SELECT count(*) FROM device_changes`).Scan(&n); err != nil {
			return err
		}
		if n != 0 {
			t.Errorf("the outsider's scope sees %d rows", n)
		}
		return nil
	}); err != nil {
		t.Fatal(err)
	}
	// And an operation of one computer cannot be reached through another.
	other := f.device(f.hq, "HQ-2")
	if _, err := f.svc.Get(f.ctx, admin, other, op); err == nil {
		t.Error("a change was read through another computer")
	}
	// Opening a change for a module nobody registered is a programming error, not a refusal.
	_, err := f.apply(admin, other, "nobody", uuid.New(), nil)
	if err == nil || !strings.Contains(err.Error(), "not registered") {
		t.Errorf("unregistered module: %v", err)
	}
	_, err = f.apply(admin, other, "linux_ssh", uuid.New(), func(r *jobs.ChangeRef) { r.WindowSeconds = 5 })
	if e, ok := apperr.As(err); !ok || e.Kind != apperr.KindInvalid {
		t.Errorf("window: %v", err)
	}
}

// Run sends a round-trip change's keep job as soon as the host reports it armed, and stops with its context.
func TestRunLoop(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	op := uuid.New()
	j, err := f.apply(admin, d, "firewall_policy", op, func(r *jobs.ChangeRef) { r.RoundTrip = true })
	if err != nil {
		t.Fatal(err)
	}
	ctx, cancel := context.WithCancel(f.ctx)
	done := make(chan struct{})
	go func() { f.svc.Run(ctx); close(done) }()
	f.finish(admin, j, d, "state=armed")
	deadline := time.Now().Add(20 * time.Second)
	for f.str(`SELECT (keep_job_id IS NOT NULL)::text FROM device_changes WHERE id = $1`, op) != "true" {
		if time.Now().After(deadline) {
			t.Fatal("the keep job was not sent")
		}
		time.Sleep(100 * time.Millisecond)
	}
	cancel()
	<-done
}

// The server names the changes it has settled, for a computer to drop its records of them: only closed ones, not a failed revert, not an
// open one, not one closed a moment ago, and nothing of another computer.
func TestSettledIDsNameOnlyWhatTheComputerMayDrop(t *testing.T) {
	f := newFixture(t)
	dev := f.device(f.hq, "HQ-1")
	other := f.device(f.hq, "HQ-2")
	add := func(device uuid.UUID, status, closed string) uuid.UUID {
		id := uuid.New()
		f.exec(`INSERT INTO device_changes (id, organization_id, site_id, device_id, module, kind, status, closed_at)
			VALUES ($1, $2, $3, $4, 'firewall_policy', 'manual', $5, `+closed+`)`, id, f.acme, f.hq, device, status)
		return id
	}
	kept := add(dev, "kept", "now() - interval '1 hour'")
	reverted := add(dev, "reverted", "now() - interval '2 hours'")
	undone := add(dev, "undone", "now() - interval '3 hours'")
	refused := add(dev, "refused", "now() - interval '4 hours'")
	add(dev, "revert_failed", "now() - interval '5 hours'")
	add(dev, "kept", "now() - interval '1 minute'")
	add(dev, "armed", "NULL")
	add(other, "kept", "now() - interval '1 hour'")
	var got []string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		var err error
		got, err = SettledIDs(f.ctx, tx, dev, time.Now())
		return err
	}); err != nil {
		t.Fatal(err)
	}
	want := []string{kept.String(), reverted.String(), undone.String(), refused.String()}
	if len(got) != len(want) {
		t.Fatalf("named %v, want %v", got, want)
	}
	for i := range want {
		if got[i] != want[i] {
			t.Errorf("named %v, want %v", got, want)
		}
	}
	// A computer with nothing settled gets an empty list (JSON [], never null).
	var none []string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		var err error
		none, err = SettledIDs(f.ctx, tx, uuid.New(), time.Now())
		return err
	}); err != nil || none == nil || len(none) != 0 {
		t.Errorf("an unknown computer: %v %v", none, err)
	}
}

// A change the host never answered for (a record stuck armed past its deadline, however it got there) stops blocking the computer: it
// becomes unknown after the grace period, one last read is sent, and a late word from the host overrides the unknown.
func TestOverdueChangeBecomesUnknownAndHeals(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	op := uuid.New()
	j, err := f.apply(admin, d, "linux_ssh", op, nil)
	if err != nil {
		t.Fatal(err)
	}
	f.finish(admin, j, d, "state=armed")

	// Past the deadline but inside the grace period: still open, and it blocks.
	f.exec(`UPDATE device_changes SET armed_at = now() - interval '12 minutes', host_deadline = now() - interval '2 minutes', next_check_at = now() + interval '1 hour' WHERE id = $1`, op)
	f.svc.Process(f.ctx)
	if got := f.status(op); got != StatusArmed {
		t.Fatalf("status %s inside the grace period", got)
	}
	if _, err := f.apply(admin, d, "linux_ssh", uuid.New(), nil); err == nil {
		t.Fatal("an overdue change inside the grace period did not block")
	}

	// Past the grace period: unknown, not blocking, one status read sent.
	f.exec(`UPDATE device_changes SET host_deadline = now() - interval '25 minutes' WHERE id = $1`, op)
	f.svc.Process(f.ctx)
	if got := f.status(op); got != StatusUnknown {
		t.Fatalf("status %s past the grace period", got)
	}
	if f.str(`SELECT (closed_at IS NOT NULL AND host_state->>'code' = 'no_answer')::text FROM device_changes WHERE id = $1`, op) != "true" {
		t.Error("the unknown change does not say why")
	}
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'change status'`); n != "1" {
		t.Fatalf("%s status jobs after expiry", n)
	}
	f.svc.Process(f.ctx)
	if n := f.str(`SELECT count(*)::text FROM jobs WHERE script_name = 'change status'`); n != "1" {
		t.Fatalf("an unknown change was read again: %s", n)
	}
	if _, err := f.apply(admin, d, "linux_ssh", uuid.New(), nil); err != nil {
		t.Fatalf("an unknown change still blocks: %v", err)
	}

	// The host's late word overrides the unknown.
	sj := uuid.MustParse(f.str(`SELECT id::text FROM jobs WHERE script_name = 'change status'`))
	f.finish(access.System("t"), &jobs.Job{ID: sj}, d, "state=reverted")
	if got := f.status(op); got != StatusReverted {
		t.Errorf("status %s after the late word", got)
	}
}

// The newest preview of a module is found for the console; a computer with none has nil, and another module's is not returned.
func TestPreviewOfFindsTheNewestPreview(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	d := f.device(f.hq, "HQ-1")
	if ch, err := f.svc.PreviewOf(f.ctx, admin, d, "firewall_policy"); err != nil || ch != nil {
		t.Fatalf("nothing previewed: %v %v", ch, err)
	}
	op := uuid.New()
	if err := f.svc.Preview(f.ctx, admin, d, "firewall_policy", op, "sha-1", json.RawMessage(`{"a":1}`), json.RawMessage(`{"p":1}`)); err != nil {
		t.Fatal(err)
	}
	ch, err := f.svc.PreviewOf(f.ctx, admin, d, "firewall_policy")
	if err != nil || ch == nil || ch.ID != op || ch.Status != StatusPreviewed || ch.Preview == nil {
		t.Fatalf("%+v %v", ch, err)
	}
	if other, err := f.svc.PreviewOf(f.ctx, admin, d, "linux_ssh"); err != nil || other != nil {
		t.Fatalf("another module's preview: %v %v", other, err)
	}
}
