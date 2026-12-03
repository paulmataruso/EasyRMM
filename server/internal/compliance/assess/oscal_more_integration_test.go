//go:build integration

package assess_test

import (
	"strings"
	"testing"

	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

func TestOSCALProfileExport(t *testing.T) {
	f := newFixture(t)
	file, err := f.svc.ExportProfile(f.ctx, f.admin, f.acme, "cmmc-l2")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(file.Name, ".profile.oscal.json") || !strings.Contains(string(file.Body), "cmmc-l2-2.0.catalog.oscal.json") || !strings.Contains(string(file.Body), `"name": "level"`) {
		t.Errorf("%s", file.Name)
	}
	if f.n(`SELECT count(*) FROM audit_log WHERE action = 'compliance.export' AND details->>'format' = 'oscal-profile' AND details->>'sha256' = $1`, file.SHA256) != 1 {
		t.Error("the export is not in the audit log")
	}
	if _, err := f.svc.ExportProfile(f.ctx, f.admin, f.acme, "nist-800-171r2"); err != nil {
		t.Error(err)
	}
	_, err = f.svc.ExportProfile(f.ctx, f.admin, f.acme, "soc2-tsc-indicative")
	code(t, err, "not_a_catalog")
	if _, err := f.svc.ExportProfile(f.ctx, f.viewer, f.acme, "cmmc-l2"); err == nil {
		t.Error("a technician exported")
	}
}

func TestOSCALResultsExport(t *testing.T) {
	f := newFixture(t)
	a := f.draft()
	req, nist := f.objectiveReq("3.1.8")
	if err := f.svc.SetObjective(f.ctx, f.admin, f.acme, a.ID, req, "a", assess.ObjectiveSet{Determination: "met", Source: "interview", Note: "Asked the IT lead."}); err != nil {
		t.Fatal(err)
	}
	file, err := f.svc.Export(f.ctx, f.admin, f.acme, a.ID, assess.FormatOSCALResults)
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(file.Name, "-results.oscal.json") || !strings.Contains(string(file.Body), `"target-id": "sp800-171r2_`+nist+`_obj.a"`) {
		t.Errorf("%s", file.Name)
	}
}

// objectiveReq is a requirement of the Level 2 framework that has a list of objectives.
func (f *fixture) objectiveReq(nist string) (req, nistID string) {
	f.t.Helper()
	err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT r.req_id, r.flags->>'nist' FROM compliance_requirements r
			WHERE r.framework_key = 'cmmc-l2' AND r.flags->>'nist' = $1 AND EXISTS (SELECT 1 FROM compliance_objectives o
				WHERE o.framework_key = r.framework_key AND o.framework_version = r.framework_version AND o.req_id = r.req_id)`, nist).Scan(&req, &nistID)
	})
	if err != nil {
		f.t.Fatal(err)
	}
	return
}

// wholeReq is a requirement of the Level 2 framework with no list of objectives.
func (f *fixture) wholeReq() (req string) {
	f.t.Helper()
	err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		return tx.QueryRow(f.ctx, `SELECT r.req_id FROM compliance_requirements r WHERE r.framework_key = 'cmmc-l2' AND NOT EXISTS (SELECT 1 FROM compliance_objectives o
			WHERE o.framework_key = r.framework_key AND o.framework_version = r.framework_version AND o.req_id = r.req_id) ORDER BY r.req_id LIMIT 1`).Scan(&req)
	})
	if err != nil {
		f.t.Fatal(err)
	}
	return
}

// A determination recorded for a whole requirement before it had objectives is shown as needing one per
// objective, and one click copies it to the objectives that have none.
func TestCopyWholeDeterminationToObjectives(t *testing.T) {
	f := newFixture(t)
	a := f.draft()
	req, nist := f.objectiveReq("3.1.8")
	if f.req(a, nist).NeedsObjectives {
		t.Fatal("a new assessment needs objectives")
	}
	_, err := f.svc.CopyWholeDetermination(f.ctx, f.admin, f.acme, a.ID, req)
	code(t, err, "nothing_to_copy")
	// What an older draft holds: a statement for the whole requirement.
	f.must(`INSERT INTO compliance_objective_results (organization_id, assessment_id, req_id, obj_id, determination, method, source, note, decided_at)
		VALUES ($1, $2, $3, '*', 'met', 'interview', 'interview', 'Asked the IT lead.', now())`, f.acme, a.ID, req)
	row := f.req(a, nist)
	if !row.NeedsObjectives || row.WholeDetermination != "met" || row.Status == assess.Met {
		t.Errorf("an old whole-requirement call: %+v", row)
	}
	// One objective already has its own call; it is left alone.
	if err := f.svc.SetObjective(f.ctx, f.admin, f.acme, a.ID, req, "a", assess.ObjectiveSet{Determination: "not_met", Source: "interview", Note: "Not so."}); err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.CopyWholeDetermination(f.ctx, f.viewer, f.acme, a.ID, req); err == nil {
		t.Error("a technician copied")
	}
	n, err := f.svc.CopyWholeDetermination(f.ctx, f.admin, f.acme, a.ID, req)
	if err != nil || n != row.Objectives-1 {
		t.Fatalf("copied %d of %d: %v", n, row.Objectives, err)
	}
	row = f.req(a, nist)
	if row.NeedsObjectives || row.ObjectivesMet != row.Objectives-1 {
		t.Errorf("after the copy: %+v", row)
	}
	if f.n(`SELECT count(*) FROM compliance_objective_results WHERE assessment_id = $1 AND req_id = $2 AND obj_id = 'a' AND determination = 'not_met'`, a.ID, req) != 1 {
		t.Error("the objective's own call was overwritten")
	}
	if f.n(`SELECT count(*) FROM audit_log WHERE action = 'compliance.objective.copy_whole' AND details->>'req' = $1`, req) != 1 {
		t.Error("the copy is not in the audit log")
	}
	_, err = f.svc.CopyWholeDetermination(f.ctx, f.admin, f.acme, a.ID, req)
	code(t, err, "nothing_to_copy")
	// A requirement with no objectives of its own has nothing to copy to.
	_, err = f.svc.CopyWholeDetermination(f.ctx, f.admin, f.acme, a.ID, f.wholeReq())
	code(t, err, "no_objectives")
}
