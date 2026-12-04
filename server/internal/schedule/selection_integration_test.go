//go:build integration

package schedule

import (
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// TestSelectionResolvedAtEachRun: a task that keeps a tag selection resolves it again at each run. A run on fewer
// devices goes ahead on those; one that grew past what was confirmed is held with selection_changed and makes no
// job, until the new number is confirmed.
func TestSelectionResolvedAtEachRun(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	sc := f.script(admin, "echo hi\n")
	d1, d2, d3 := f.device("a"), f.device("b"), f.device("c")
	tag := func(d uuid.UUID) {
		f.exec(`INSERT INTO device_tags (device_id, organization_id, tag) VALUES ($1, $2, 'kiosk')`, d, f.acme)
	}
	tag(d1)
	tag(d2)
	sel := jobs.Selection{Kind: jobs.SelTag, ID: f.acme, Tag: "kiosk"}

	in := f.input(sc, daily())
	in.Selection, in.ConfirmCount = &sel, 3
	if _, err := f.svc.Create(f.ctx, admin, in); err == nil {
		t.Fatal("a wrong confirmed number")
	}
	in.ConfirmCount = 2
	in.DeviceIDs = []uuid.UUID{d1}
	if _, err := f.svc.Create(f.ctx, admin, in); err == nil {
		t.Fatal("devices and a selection")
	}
	in.DeviceIDs = nil
	task, err := f.svc.Create(f.ctx, admin, in)
	if err != nil {
		t.Fatal(err)
	}
	if task.Targets.Selection == nil || task.Targets.Confirmed != 2 {
		t.Fatalf("targets: %+v", task.Targets)
	}
	fire := func(at time.Time) *Run {
		t.Helper()
		f.at = at
		if err := f.svc.Fire(f.ctx); err != nil {
			t.Fatal(err)
		}
		return f.runs(task.ID)[0]
	}
	jobRuns := func(r *Run) int {
		if len(r.JobIDs) == 0 {
			return 0
		}
		return f.count(`SELECT count(*) FROM job_runs WHERE job_id = $1`, r.JobIDs[0])
	}

	// A device loses the tag: the run goes ahead on one.
	f.exec(`DELETE FROM device_tags WHERE device_id = $1`, d2)
	r1 := fire(time.Date(2026, 1, 6, 8, 0, 20, 0, time.UTC))
	if r1.State != RunSucceeded || jobRuns(r1) != 1 {
		t.Fatalf("shrunk: %+v (%d)", r1, jobRuns(r1))
	}

	// Two more gain it: 3 now, 2 confirmed. Held, nothing made.
	tag(d2)
	tag(d3)
	r2 := fire(time.Date(2026, 1, 7, 8, 0, 20, 0, time.UTC))
	if r2.State != RunSkipped || len(r2.JobIDs) != 0 || !strings.Contains(r2.Detail, "selection_changed") {
		t.Fatalf("grown: %+v", r2)
	}

	// Confirming the new number releases it; a wrong number does not.
	wrong, right := 2, 3
	if _, err := f.svc.Update(f.ctx, admin, task.ID, Patch{ConfirmCount: &wrong}); err == nil {
		t.Fatal("a wrong confirmation")
	}
	if _, err := f.svc.Update(f.ctx, admin, task.ID, Patch{ConfirmCount: &right}); err != nil {
		t.Fatal(err)
	}
	r3 := fire(time.Date(2026, 1, 8, 8, 0, 20, 0, time.UTC))
	if r3.State != RunSucceeded || jobRuns(r3) != 3 {
		t.Fatalf("released: %+v (%d)", r3, jobRuns(r3))
	}
	// Naming devices again drops the selection.
	ids := []uuid.UUID{d1}
	got, err := f.svc.Update(f.ctx, admin, task.ID, Patch{DeviceIDs: &ids})
	if err != nil || got.Targets.Selection != nil {
		t.Fatalf("devices replace the selection: %+v %v", got, err)
	}
}
