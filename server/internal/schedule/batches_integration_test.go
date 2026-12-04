//go:build integration

package schedule

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// TestSelectionPastOneJobRunsInBatches: a tag that resolves to more devices than a job holds is confirmed once and run
// as jobs of at most 500 devices under the one run and its one audit record.
func TestSelectionPastOneJobRunsInBatches(t *testing.T) {
	f := newFixture(t)
	admin := f.user("admin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})
	sc := f.script(admin, "echo hi\n")
	f.exec(`INSERT INTO devices (organization_id, site_id, name, hostname, platform, agent_public_key, enrolled_at, agent_last_seen_at)
		SELECT $1, $2, 'bulk-' || n, 'bulk-' || n, 'linux', sha256(('k' || n)::bytea), now(), now() FROM generate_series(1, 501) n`, f.acme, f.hq)
	f.exec(`INSERT INTO device_tags (device_id, organization_id, tag) SELECT id, organization_id, 'big' FROM devices`)
	in := f.input(sc, daily())
	in.Selection = &jobs.Selection{Kind: jobs.SelTag, ID: f.acme, Tag: "big"}
	in.ConfirmCount = 500
	if _, err := f.svc.Create(f.ctx, admin, in); err == nil {
		t.Fatal("a wrong confirmed number")
	}
	in.ConfirmCount = 501
	task, err := f.svc.Create(f.ctx, admin, in)
	if err != nil {
		t.Fatal(err)
	}
	f.at = time.Date(2026, 1, 6, 8, 0, 20, 0, time.UTC)
	if err := f.svc.Fire(f.ctx); err != nil {
		t.Fatal(err)
	}
	runs := f.runs(task.ID)
	if len(runs) != 1 || runs[0].State != RunSucceeded || len(runs[0].JobIDs) != 2 {
		t.Fatalf("runs: %+v", runs)
	}
	if n := f.count(`SELECT count(*) FROM job_runs WHERE job_id = ANY ($1)`, runs[0].JobIDs); n != 501 {
		t.Fatalf("%d job runs", n)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'automation.run_started'`); n != 1 {
		t.Fatalf("%d run_started records", n)
	}
}
