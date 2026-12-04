//go:build integration

package diskselftest

import (
	"context"
	"crypto/ed25519"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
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

type fixture struct {
	t    *testing.T
	ctx  context.Context
	db   *database.DB
	jobs *jobs.Service
	svc  *Service
	acme uuid.UUID
	hq   uuid.UUID
	oth  uuid.UUID
}

func newFixture(t *testing.T) *fixture {
	t.Helper()
	inst := testdb.New(t)
	f := &fixture{t: t, ctx: context.Background(), db: inst.DB}
	_, priv, _ := ed25519.GenerateKey(rand.Reader)
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	logger := audit.New(inst.DB, time.Now)
	f.jobs = jobs.New(inst.DB, logger, jobkeys.Static(priv), 90*24*time.Hour, 30*24*time.Hour, log)
	f.svc = New(inst.DB, f.jobs)
	f.acme = f.id(`INSERT INTO organizations (name) VALUES ('Acme') RETURNING id`)
	f.hq = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'HQ') RETURNING id`, f.acme)
	f.oth = f.id(`INSERT INTO sites (organization_id, name) VALUES ($1, 'Branch') RETURNING id`, f.acme)
	return f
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

func (f *fixture) device(site uuid.UUID, name, platform string) uuid.UUID {
	f.t.Helper()
	key := make([]byte, 32)
	_, _ = rand.Read(key)
	return f.id(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		VALUES ((SELECT organization_id FROM sites WHERE id = $1), $1, $2, $2, $3, $4, now(), now()) RETURNING id`, site, name, platform, key)
}

// disk gives a device a disk in its last health report and returns its key.
func (f *fixture) disk(device uuid.UUID, name string, missing bool) string {
	f.t.Helper()
	key := f.str(`SELECT easyrmm_disk_key($1, 'Example SSD', $2)`, name, name+"-serial")
	f.exec(`INSERT INTO device_disk_health (device_id, disk_key, unstable, name, model, serial, state, reason, detail, read_at, received_at,
			protocol, route, facts, attributes, judged_reason, judged_detail, missing_since)
		VALUES ($1, $2, false, $3, 'Example SSD', $4, 'healthy', '', '', now(), now(), 'ata', 'sg', '[]', '[]', '', '', CASE WHEN $5 THEN now() END)`,
		device, key, name, name+"-serial", missing)
	return key
}

func (f *fixture) str(sql string, args ...any) string {
	f.t.Helper()
	var s string
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&s) }); err != nil {
		f.t.Fatal(err)
	}
	return s
}

func TestSelfTestJobs(t *testing.T) {
	f := newFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	viewer := f.user("viewer@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	win := f.device(f.hq, "HQ-WIN", "windows")
	branch := f.device(f.oth, "BR-LNX", "linux")
	sda := f.disk(lnx, "sda", false)
	gone := f.disk(lnx, "sdb", true)
	odd := f.disk(lnx, "weird disk", false)
	branchDisk := f.disk(branch, "sda", false)

	// A technician and a viewer may not: the test writes to the drive.
	for _, c := range []access.Caller{tech, viewer} {
		if _, err := f.svc.Start(f.ctx, c, lnx, sda, ActionShort); !errors.Is(err, apperr.ErrForbidden) && !errors.Is(err, apperr.ErrNotFound) {
			t.Errorf("without disk.selftest: %v", err)
		}
	}
	// A site administrator may not at another site.
	if _, err := f.svc.Start(f.ctx, siteAdmin, branch, branchDisk, ActionShort); err == nil {
		t.Error("another site's computer")
	}
	for _, c := range []struct {
		name, device, key, action string
	}{
		{"a Linux disk's key on a Windows computer", win.String(), sda, ActionShort},
		{"a disk the report no longer lists", lnx.String(), gone, ActionShort},
		{"a key that is no disk", lnx.String(), "00000000000000000000000000000000", ActionShort},
		{"a name no self-test can address", lnx.String(), odd, ActionShort},
		{"an unknown action", lnx.String(), sda, "abort"},
	} {
		if _, err := f.svc.Start(f.ctx, siteAdmin, uuid.MustParse(c.device), c.key, c.action); err == nil {
			t.Errorf("%s accepted", c.name)
		}
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE kind = 'disk_selftest'`); n != 0 {
		t.Fatalf("%d jobs after the refusals", n)
	}

	// A site administrator starts each action: a signed native job with the action and the disk.
	for _, action := range []string{ActionShort, ActionExtended, ActionLog} {
		j, err := f.svc.Start(f.ctx, siteAdmin, lnx, sda, action)
		if err != nil {
			t.Fatalf("%s: %v", action, err)
		}
		if j.Kind != jobs.KindDiskSelfTest {
			t.Errorf("%s: kind %q", action, j.Kind)
		}
		var payload json.RawMessage
		var signed bool
		f.read(`SELECT native, signed_bytes > 0 FROM jobs WHERE id = $1`, []any{j.ID}, &payload, &signed)
		var p map[string]string
		if err := json.Unmarshal(payload, &p); err != nil || p["action"] != action || p["disk"] != "sda" {
			t.Errorf("%s: payload %s", action, payload)
		}
		if !signed {
			t.Errorf("%s: not signed (no signed size recorded)", action)
		}
	}
	// Each job is recorded, naming the disk and the action, and never a serial number.
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1 AND details->>'disk' = 'sda'
		AND details->>'action' IN ('short', 'extended', 'log') AND details::text NOT LIKE '%serial%'`, AuditAction); n != 3 {
		t.Fatalf("%d audit records", n)
	}
	// The run reaches the agent with the script and arguments, and its result needs no reader's work.
	run := f.exec1(`SELECT id FROM job_runs WHERE device_id = $1 ORDER BY created_at LIMIT 1`, lnx)
	if _, err := f.jobs.Start(f.ctx, lnx, run); err != nil {
		t.Fatal(err)
	}
	zero := 0
	if err := f.jobs.Result(f.ctx, lnx, run, agentproto.ResultRequest{Status: jobs.StatusSucceeded, ExitCode: &zero, Stdout: "Self-test has begun\n"}); err != nil {
		t.Fatal(err)
	}
	if st := f.str(`SELECT status FROM job_runs WHERE id = $1`, run); st != jobs.StatusSucceeded {
		t.Errorf("run %s", st)
	}
}

// TestWindowsSelfTestIsANativeJob: on a Windows computer the self-test is the
// agent's own handler with its parameters, not a script; it needs an agent that
// takes parameters; and a result that says no fails the run with the reason.
func TestWindowsSelfTestIsANativeJob(t *testing.T) {
	f := newFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	win := f.device(f.hq, "HQ-WIN", "windows")
	disk := f.disk(win, "PhysicalDrive1", false)
	other := f.disk(win, "sda", false)

	// An agent that does not list parameters is told to update.
	if _, err := f.svc.Start(f.ctx, siteAdmin, win, disk, ActionShort); err == nil {
		t.Fatal("an agent that takes no parameters was sent a native job")
	}
	f.exec(`UPDATE devices SET agent_version = '1.0.0', agent_accepts = '{job.params,job.native}', agent_accepts_build = '1.0.0' WHERE id = $1`, win)
	// A Linux name on a Windows computer is no disk a self-test can address.
	if _, err := f.svc.Start(f.ctx, siteAdmin, win, other, ActionShort); err == nil {
		t.Error("a Linux disk name on Windows")
	}
	j, err := f.svc.Start(f.ctx, siteAdmin, win, disk, ActionExtended)
	if err != nil {
		t.Fatal(err)
	}
	var shell, body string
	var params []byte
	f.read(`SELECT shell, body, params FROM jobs WHERE id = $1`, []any{j.ID}, &shell, &body, &params)
	var p agentproto.DiskSelfTestParams
	if shell != agentproto.ShellNative || body != agentproto.NativeDiskSelfTest || json.Unmarshal(params, &p) != nil ||
		p.Action != "extended" || p.Disk != "PhysicalDrive1" {
		t.Fatalf("job %q %q %s", shell, body, params)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1 AND details->>'disk' = 'PhysicalDrive1' AND details->>'scheduled' = 'false'`, AuditAction); n != 1 {
		t.Errorf("%d audit records", n)
	}

	// The agent's answer "no" fails the run with its reason; "yes" and output with no result line do not.
	run := f.exec1(`SELECT id FROM job_runs WHERE job_id = $1`, j.ID)
	if _, err := f.jobs.Start(f.ctx, win, run); err != nil {
		t.Fatal(err)
	}
	zero := 0
	no := agentproto.NativeResult(1, nil, "device_refused", "A self-test is already running on this drive.")
	if err := f.jobs.Result(f.ctx, win, run, agentproto.ResultRequest{Status: jobs.StatusSucceeded, ExitCode: &zero, Stdout: "text\n" + no}); err != nil {
		t.Fatal(err)
	}
	var status, msg string
	f.read(`SELECT status, coalesce(error, '') FROM job_runs WHERE id = $1`, []any{run}, &status, &msg)
	if status != jobs.StatusFailed || msg != "The script finished, but the drive could not do it: A self-test is already running on this drive." {
		t.Errorf("run %s: %q", status, msg)
	}
}

func TestNativeFailure(t *testing.T) {
	no := agentproto.NativeResult(1, nil, "x", "")
	yes := agentproto.NativeResult(1, agentproto.DiskSelfTestResult{Action: "log"}, "", "")
	for _, c := range []struct {
		out    string
		msg    string
		failed bool
	}{
		{"", "", false},
		{"smartctl output\n", "", false},
		{"text\n" + yes, "", false},
		{no, "no reason was given", true},
		{"text\n" + agentproto.NativeResult(1, nil, "x", "Nope."), "Nope.", true},
		{agentproto.NativeResultPrefix + "{not json", "", false},
	} {
		if msg, failed := nativeFailure(c.out); msg != c.msg || failed != c.failed {
			t.Errorf("%q: %q, %v", c.out, msg, failed)
		}
	}
}

func TestWindowsDiagnostics(t *testing.T) {
	f := newFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	win := f.device(f.hq, "HQ-WIN", "windows")
	lnx := f.device(f.hq, "HQ-LNX", "linux")

	for _, c := range []struct {
		name, action, volume string
		device               uuid.UUID
		as                   access.Caller
	}{
		{"a technician", ActionMemTest, "", win, tech},
		{"a Linux computer", ActionChkdsk, "C:", lnx, siteAdmin},
		{"no volume", ActionChkdsk, "", win, siteAdmin},
		{"a path for a volume", ActionChkdsk, `C:\Windows`, win, siteAdmin},
		{"an option for a volume", ActionChkdsk, "C: /f", win, siteAdmin},
		{"an unknown action", "repair", "C:", win, siteAdmin},
	} {
		if _, err := f.svc.Diagnose(f.ctx, c.as, c.device, c.action, c.volume); err == nil {
			t.Errorf("%s accepted", c.name)
		}
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE kind = 'disk_selftest'`); n != 0 {
		t.Fatalf("%d jobs after the refusals", n)
	}

	for _, c := range []struct{ action, volume, arg string }{
		{ActionChkdsk, " d: ", "D:"}, {ActionMemTest, "ignored", ""}, {ActionMemCancel, "", ""}, {ActionMemResult, "", ""},
	} {
		j, err := f.svc.Diagnose(f.ctx, siteAdmin, win, c.action, c.volume)
		if err != nil {
			t.Fatalf("%s: %v", c.action, err)
		}
		var shell string
		var argCount int
		var timeout int
		f.read(`SELECT shell, arg_count, timeout_seconds FROM jobs WHERE id = $1`, []any{j.ID}, &shell, &argCount, &timeout)
		want := []string{c.action}
		if c.arg != "" {
			want = append(want, c.arg)
		}
		if shell != agentproto.ShellPowerShell || argCount != len(want) {
			t.Errorf("%s: %s, %d arguments, want %d", c.action, shell, argCount, len(want))
		}
		if (c.action == ActionChkdsk) != (timeout == scanTimeout) {
			t.Errorf("%s: timeout %d", c.action, timeout)
		}
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1 AND details->>'action' IN ('chkdsk', 'memtest', 'memtest_cancel', 'memtest_result')`, AuditAction); n != 4 {
		t.Errorf("%d audit records", n)
	}
}

// StartAll starts a test on each disk a test can address and skips the rest:
// a disk the report no longer lists, a disk that was not read (unsupported), an
// odd name; and it does so only for a caller who may.
func TestStartAll(t *testing.T) {
	f := newFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	lnx := f.device(f.hq, "HQ-LNX", "linux")
	f.disk(lnx, "sda", false)
	f.disk(lnx, "nvme0n1", false)
	f.disk(lnx, "sdb", true)
	f.disk(lnx, "weird disk", false)
	virt := f.disk(lnx, "sdc", false)
	f.exec(`UPDATE device_disk_health SET state = 'unsupported', reason = 'virtual_machine' WHERE device_id = $1 AND disk_key = $2`, lnx, virt)

	if _, err := f.svc.StartAll(f.ctx, tech, lnx, ActionShort); err == nil {
		t.Error("a technician started tests")
	}
	if _, err := f.svc.StartAll(f.ctx, siteAdmin, lnx, ActionLog); err == nil {
		t.Error("log is not a scheduled action")
	}
	ids, err := f.svc.StartAll(f.ctx, siteAdmin, lnx, ActionExtended)
	if err != nil || len(ids) != 2 {
		t.Fatalf("%v, %v", ids, err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1 AND details->>'scheduled' = 'true' AND details->>'action' = 'extended'`, AuditAction); n != 2 {
		t.Errorf("%d audit records", n)
	}
	none := f.device(f.hq, "HQ-NONE", "linux")
	if ids, err := f.svc.StartAll(f.ctx, siteAdmin, none, ActionShort); err != nil || len(ids) != 0 {
		t.Errorf("a computer with no disks: %v, %v", ids, err)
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

func (f *fixture) exec1(sql string, args ...any) uuid.UUID {
	f.t.Helper()
	var id uuid.UUID
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(&id) }); err != nil {
		f.t.Fatal(err)
	}
	return id
}

func (f *fixture) read(sql string, args []any, dest ...any) {
	f.t.Helper()
	if err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error { return tx.QueryRow(f.ctx, sql, args...).Scan(dest...) }); err != nil {
		f.t.Fatal(err)
	}
}

// A finished volume scan and memory-test result are kept as the computer's
// hardware items: one row per volume, one for the memory test, replaced by the
// next run, and a failed memory test is a count the hardware_errors alert reads.
func TestDiagnosticsAreKeptAsHardwareItems(t *testing.T) {
	f := newFixture(t)
	win := f.device(f.hq, "HQ-WIN", "windows")
	record := func(action, volume, out string) {
		t.Helper()
		payload, _ := json.Marshal(map[string]string{"action": action, "volume": volume})
		err := f.db.InTx(f.ctx, database.System, func(tx pgx.Tx) error {
			return recordDiagnostic(f.ctx, tx, jobs.NativeResult{Device: win, Payload: payload, Stdout: out})
		})
		if err != nil {
			t.Fatal(err)
		}
	}
	record(ActionChkdsk, "C:", "Windows has scanned the file system and found no problems.")
	record(ActionMemResult, "", "2026-12-02 10:00:00Z  event 1202\nmemory errors")
	record(ActionMemTest, "", "scheduled") // keeps nothing
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND kind = 'diagnostic'`, win); n != 2 {
		t.Fatalf("%d rows", n)
	}
	if s := f.str(`SELECT state FROM device_hardware_items WHERE device_id = $1 AND item_key = 'memtest'`, win); s != "failing" {
		t.Errorf("memtest %s", s)
	}
	record(ActionChkdsk, "C:", "Windows has scanned the file system and found problems.")
	if s := f.str(`SELECT state FROM device_hardware_items WHERE device_id = $1 AND item_key = 'chkdsk:C:'`, win); s != "failing" {
		t.Errorf("the next scan replaces the row: %s", s)
	}
	if n := f.count(`SELECT count(*) FROM device_hardware_items WHERE device_id = $1 AND kind = 'diagnostic'`, win); n != 2 {
		t.Errorf("%d rows after the second scan", n)
	}
}
