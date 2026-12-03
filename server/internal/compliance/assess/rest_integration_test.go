//go:build integration

package assess_test

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess"
	"github.com/paulmataruso/easyrmm/server/internal/database"
)

// A scan decides the objective a control directly shows, and nothing else of the requirement (SP 800-171A).
func TestScanDecidesOnlyTheObjectiveItShows(t *testing.T) {
	f := newFixture(t)
	a := f.draft()
	f.scopeDevice(a, "cui")
	var req, nist, obj string
	var controls []string
	err := f.db.ReadTx(f.ctx, database.System, func(tx pgx.Tx) error {
		if err := tx.QueryRow(f.ctx, `SELECT m.req_id, r.flags->>'nist', m.obj_id FROM compliance_mappings m
			JOIN compliance_requirements r USING (framework_key, framework_version, req_id)
			WHERE m.framework_key = 'cmmc-l2' AND m.relation = 'satisfies_objective' AND m.obj_id IS NOT NULL AND r.flags->>'nist' = '3.1.8'`).
			Scan(&req, &nist, &obj); err != nil {
			return err
		}
		rows, err := tx.Query(f.ctx, `SELECT control_id FROM compliance_mappings WHERE framework_key = 'cmmc-l2' AND req_id = $1 AND obj_id = $2
			AND relation = 'satisfies_objective' AND control_id LIKE 'win.%'`, req, obj)
		if err != nil {
			return err
		}
		defer rows.Close()
		for rows.Next() {
			var c string
			if err := rows.Scan(&c); err != nil {
				return err
			}
			controls = append(controls, c)
		}
		return rows.Err()
	})
	if err != nil || obj != "b" || len(controls) == 0 {
		t.Fatalf("3.1.8: objective %q, controls %v, %v", obj, controls, err)
	}
	// Linux controls on this Windows computer have no result: every mapped control must have one that meets.
	f.must(`DELETE FROM compliance_mappings WHERE framework_key = 'cmmc-l2' AND req_id = $1 AND obj_id = $2 AND control_id LIKE 'linux.%'`, req, obj)
	for _, c := range controls {
		f.result(c, "in_place")
	}
	if _, err := f.svc.Refresh(f.ctx, f.admin, f.acme, a.ID); err != nil {
		t.Fatal(err)
	}
	d, err := f.svc.Requirement(f.ctx, f.admin, f.acme, a.ID, req)
	if err != nil {
		t.Fatal(err)
	}
	if len(d.ObjectiveList) != 2 {
		t.Fatalf("3.1.8 has %d objectives, want 2 (SP 800-171A)", len(d.ObjectiveList))
	}
	for _, o := range d.ObjectiveList {
		switch {
		case o.ID == "a" && (o.Determination != assess.NotAssessed || len(o.Controls) != 0):
			t.Errorf("objective a (the means is defined) is for a person: %+v", o)
		case o.ID == "b" && o.Determination != assess.Met:
			t.Errorf("objective b with every control meeting: %+v", o)
		}
	}
	// One objective met out of two: the requirement is not met by the scan.
	if d.Status == assess.Met {
		t.Errorf("the requirement is %s with one objective left to a person", d.Status)
	}
	// A failing control fails its objective.
	f.result(controls[0], "not_in_place")
	if _, err := f.svc.Refresh(f.ctx, f.admin, f.acme, a.ID); err != nil {
		t.Fatal(err)
	}
	if r := f.req(a, nist); r.Status != assess.NotMet {
		t.Errorf("a failing control: %s", r.Status)
	}
}

func TestOSCALCatalogExport(t *testing.T) {
	f := newFixture(t)
	file, err := f.svc.ExportCatalog(f.ctx, f.admin, f.acme, "nist-800-171r2")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.HasSuffix(file.Name, ".catalog.oscal.json") || file.SHA256 == "" {
		t.Errorf("%+v", file.Name)
	}
	var m map[string]map[string]any
	if err := json.Unmarshal(file.Body, &m); err != nil {
		t.Fatal(err)
	}
	if m["catalog"]["metadata"].(map[string]any)["oscal-version"] != "1.2.3" {
		t.Error("not the pinned OSCAL version")
	}
	if !strings.Contains(string(file.Body), `"sp800-171r2_3.1.8_obj.b"`) || !strings.Contains(string(file.Body), "Limit system access to authorized users") {
		t.Error("the catalog lacks the objectives or the requirement text")
	}
	if f.n(`SELECT count(*) FROM audit_log WHERE action = 'compliance.export' AND details->>'format' = 'oscal-catalog' AND details->>'sha256' = $1`, file.SHA256) != 1 {
		t.Error("the export is not in the audit log")
	}
	// The views that are ours, or held for review, are not catalogs.
	for _, k := range []string{"soc2-tsc-indicative", "gdpr-indicative", "cis-xref"} {
		if _, err := f.svc.ExportCatalog(f.ctx, f.admin, f.acme, k); err == nil {
			t.Errorf("%s was exported as a catalog", k)
		} else {
			code(t, err, "not_a_catalog")
		}
	}
	for _, k := range []string{"nist-800-53r5", "nist-csf-2", "hipaa-security", "cmmc-l2"} {
		if _, err := f.svc.ExportCatalog(f.ctx, f.admin, f.acme, k); err != nil {
			t.Errorf("%s: %v", k, err)
		}
	}
	if _, err := f.svc.ExportCatalog(f.ctx, f.admin, f.acme, "nope"); err == nil {
		t.Error("a framework that does not exist was exported")
	}
	// The permission is the export one, in this organization.
	if _, err := f.svc.ExportCatalog(f.ctx, f.viewer, f.acme, "nist-csf-2"); err == nil {
		t.Error("a technician exported")
	}
	if _, err := f.svc.ExportCatalog(f.ctx, f.other, f.acme, "nist-csf-2"); err == nil {
		t.Error("another organization's administrator exported")
	}
}

func TestRetentionPurge(t *testing.T) {
	f := newFixture(t)
	_, _, ctl := f.mapped(5)
	old := time.Now().AddDate(-7, 0, 0)
	hist := func(at time.Time, state string) {
		scan := f.id(`INSERT INTO compliance_scans (organization_id, trigger, selection, state, finished_at) VALUES ($1, 'manual', '{}', 'done', now()) RETURNING id`, f.acme)
		f.must(`INSERT INTO compliance_results_history (organization_id, scan_id, device_id, control_id, control_version, state, checked_at) VALUES ($1, $2, $3, $4, 1, $5, $6)`,
			f.acme, scan, f.dev, ctl, state, at)
	}
	hist(old.AddDate(-1, 0, 0), "not_in_place") // old and replaced: goes
	hist(old, "in_place")                       // old and replaced: goes
	hist(time.Now().AddDate(-1, 0, 0), "in_place")
	hist(time.Now(), "in_place") // the latest

	// Evidence: superseded and old goes; old but still current stays; superseded but recent stays.
	ev := func(collected time.Time, superseded *uuid.UUID, expires *time.Time) uuid.UUID {
		return f.id(`INSERT INTO compliance_evidence (organization_id, kind, title, url, sha256, collected_at, superseded_by, expires_at)
			VALUES ($1, 'link', 'x', 'https://example.test', 'h', $2, $3, $4) RETURNING id`, f.acme, collected, superseded, expires)
	}
	current := ev(old, nil, nil)
	oldSuperseded := ev(old, &current, nil)
	oldExpired := ev(old, nil, ptr(old.AddDate(1, 0, 0)))
	recentSuperseded := ev(time.Now(), &current, nil)
	_ = oldSuperseded
	_ = oldExpired
	_ = recentSuperseded

	// The default period is 6 years; the settings can change it.
	p, err := f.svc.RetentionPreview(f.ctx, f.admin, f.acme)
	if err != nil {
		t.Fatal(err)
	}
	if p.Years != 6 || p.Done || p.Results != 2 || p.Evidence != 2 {
		t.Fatalf("preview: %+v", p)
	}
	if f.n(`SELECT count(*) FROM compliance_results_history WHERE organization_id = $1`, f.acme) != 4 {
		t.Fatal("the preview removed something")
	}
	if _, err := f.svc.RetentionPreview(f.ctx, f.viewer, f.acme); err == nil {
		t.Error("a technician read the preview")
	}

	// A purge needs a fresh step-up, and says so in the audit log.
	f.step.err = errors.New("step-up needed")
	if _, err := f.svc.PurgeRetention(f.ctx, f.admin, f.acme); err == nil {
		t.Fatal("a purge went through without step-up")
	}
	if f.n(`SELECT count(*) FROM compliance_results_history WHERE organization_id = $1`, f.acme) != 4 {
		t.Fatal("a refused purge removed something")
	}
	f.step.err = nil
	if _, err := f.svc.PurgeRetention(f.ctx, f.other, f.acme); err == nil {
		t.Error("another organization's administrator purged")
	}
	got, err := f.svc.PurgeRetention(f.ctx, f.admin, f.acme)
	if err != nil {
		t.Fatal(err)
	}
	if !got.Done || got.Results != 2 || got.Evidence != 2 {
		t.Fatalf("purge: %+v", got)
	}
	if f.n(`SELECT count(*) FROM compliance_results_history WHERE organization_id = $1`, f.acme) != 2 {
		t.Error("the recent results, the latest one among them, must stay")
	}
	if f.n(`SELECT count(*) FROM compliance_results WHERE organization_id = $1 AND control_id = $2 AND state = 'in_place'`, f.acme, ctl) != 1 {
		t.Error("the current result is gone")
	}
	if f.n(`SELECT count(*) FROM compliance_evidence WHERE organization_id = $1`, f.acme) != 2 {
		t.Error("only the superseded old item and the expired old item go")
	}
	if f.n(`SELECT count(*) FROM audit_log WHERE action = 'compliance.retention_purge' AND organization_id = $1 AND details->>'stepUp' = 'true'
		AND (details->>'results')::int = 2 AND (details->>'evidence')::int = 2`, f.acme) != 1 {
		t.Error("the purge is not in the audit log with its counts")
	}

	// Outside the purge nothing can be deleted: the triggers still hold.
	if err := f.exec(`DELETE FROM compliance_results_history WHERE organization_id = $1`, f.acme); err == nil {
		t.Error("history was deleted outside a purge")
	}
	if err := f.exec(`DELETE FROM compliance_evidence WHERE organization_id = $1`, f.acme); err == nil {
		t.Error("evidence was deleted outside a purge")
	}
}

// Evidence that a kept assessment still points at is not purged, whatever its age.
func TestRetentionKeepsEvidenceOfARecentAssessment(t *testing.T) {
	f := newFixture(t)
	a := f.draft()
	old := time.Now().AddDate(-8, 0, 0)
	by := f.id(`INSERT INTO compliance_evidence (organization_id, kind, title, url, sha256, collected_at) VALUES ($1, 'link', 'new', 'https://example.test', 'h', now()) RETURNING id`, f.acme)
	e := f.id(`INSERT INTO compliance_evidence (organization_id, kind, title, url, sha256, collected_at, superseded_by) VALUES ($1, 'link', 'old', 'https://example.test', 'h', $2, $3) RETURNING id`, f.acme, old, by)
	f.must(`INSERT INTO compliance_evidence_links (organization_id, evidence_id, assessment_id, req_id) VALUES ($1, $2, $3, 'x')`, f.acme, e, a.ID)
	p, err := f.svc.RetentionPreview(f.ctx, f.admin, f.acme)
	if err != nil || p.Evidence != 0 {
		t.Fatalf("an item an assessment from this year uses: %+v %v", p, err)
	}
	// With the assessment old too, the item goes; the newer one it was superseded by stays.
	f.must(`UPDATE compliance_assessments SET created_at = $2 WHERE id = $1`, a.ID, old)
	if p, err = f.svc.RetentionPreview(f.ctx, f.admin, f.acme); err != nil || p.Evidence != 1 {
		t.Fatalf("after the assessment aged: %+v %v", p, err)
	}
}
