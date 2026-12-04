//go:build integration

package schedule

import (
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/diskselftest"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// diskOf gives a device a disk in its last health report.
func (f *fixture) diskOf(device any, name string) {
	f.t.Helper()
	f.exec(`INSERT INTO device_disk_health (device_id, disk_key, unstable, name, model, serial, state, reason, detail, read_at, received_at,
			protocol, route, facts, attributes, judged_reason, judged_detail)
		VALUES ($1, easyrmm_disk_key($2, 'Example SSD', $2), false, $2, 'Example SSD', $2, 'healthy', '', '', now(), now(), 'ata', 'sg', '[]', '[]', '', '')`,
		device, name)
}

// A self-test task starts a test on each disk of each device it reaches, as its
// owner, who needs the right to run self-tests (not the right to run scripts).
func TestSelfTestStep(t *testing.T) {
	f := newFixture(t)
	f.svc.SetSelfTests(diskselftest.New(f.db, f.jobs))
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme})
	a, b := f.device("lin-a"), f.device("lin-b")
	f.device("lin-none")
	f.diskOf(a, "sda")
	f.diskOf(a, "nvme0n1")
	f.diskOf(b, "sda")

	// A technician may run scripts but not drive self-tests: no such task.
	if _, err := f.svc.Create(f.ctx, tech, f.action(StepSelfTest, Step{Action: "short"})); err == nil {
		t.Fatal("a technician made a self-test task")
	}
	if _, err := f.svc.Create(f.ctx, admin, f.action(StepSelfTest, Step{Action: "log"})); err == nil {
		t.Fatal("a self-test task with the action log")
	}
	task, err := f.svc.Create(f.ctx, admin, f.action(StepSelfTest, Step{Action: "extended"}))
	if err != nil {
		t.Fatal(err)
	}
	f.fireAt(due)
	r := f.runs(task.ID)
	if len(r) != 1 || r[0].State != RunSucceeded || len(r[0].JobIDs) != 3 {
		t.Fatalf("runs: %+v", r)
	}
	if n := f.count(`SELECT count(*) FROM jobs WHERE id = ANY($1) AND kind = 'disk_selftest' AND native->>'action' = 'extended'`, r[0].JobIDs); n != 3 {
		t.Fatalf("%d self-test jobs", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'device.disk_selftest' AND details->>'scheduled' = 'true'`); n != 3 {
		t.Fatalf("%d audit records say the test was scheduled", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.create' AND details->>'stepKind' = 'selftest'`); n != 1 {
		t.Fatalf("%d create records name the step", n)
	}

	// An owner who has lost the right when the task fires does not get tests started.
	before := f.count(`SELECT count(*) FROM jobs WHERE kind = 'disk_selftest'`)
	f.principals[admin.Actor.ID] = tech.Principal
	f.fireAt(due.Add(24 * time.Hour))
	r = f.runs(task.ID)
	failed := 0
	for _, run := range r {
		if run.State == RunFailed && strings.Contains(run.Detail, "run drive self-tests") {
			failed++
		}
	}
	if failed != 1 || f.count(`SELECT count(*) FROM jobs WHERE kind = 'disk_selftest'`) != before {
		t.Fatalf("the lapsed owner's run: %+v", r)
	}
}

// Without the self-test service the task fails with a reason, and makes no job.
func TestSelfTestStepNeedsTheService(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	f.diskOf(f.device("lin-a"), "sda")
	task, err := f.svc.Create(f.ctx, admin, f.action(StepSelfTest, Step{Action: "short"}))
	if err != nil {
		t.Fatal(err)
	}
	f.fireAt(due)
	r := f.runs(task.ID)
	if len(r) != 1 || r[0].State != RunFailed || !strings.Contains(r[0].Detail, "not available") || len(r[0].JobIDs) != 0 {
		t.Fatalf("runs: %+v", r)
	}
}
