//go:build integration

package monitoring

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// Policies of kind log name a detection (ADR-0060, slice 8): the same checks
// as every policy, and the evaluation of measurements leaves their alerts to
// the log detection service.
func TestLogPolicies(t *testing.T) {
	f := newFixture(t)
	orgAdmin := f.user("orgadmin@example.com", rbac.Assignment{Role: rbac.RoleOrgAdmin, OrganizationID: f.acme})

	bad := []struct {
		in    PolicyInput
		field string
	}{
		{PolicyInput{Name: "x", Kind: KindLog, Severity: SeverityWarning}, "checkName"},                                                    // no detection
		{PolicyInput{Name: "x", Kind: KindLog, CheckName: ref("nope"), Severity: SeverityWarning}, "checkName"},                            // unknown
		{PolicyInput{Name: "x", Kind: KindLog, CheckName: ref("failed_signins"), Severity: SeverityWarning, Minutes: 10}, "threshold"},     // counted needs a threshold
		{PolicyInput{Name: "x", Kind: KindLog, CheckName: ref("failed_signins"), Threshold: ref(5), Severity: SeverityWarning}, "minutes"}, // and minutes
	}
	for i, c := range bad {
		c.in.OrganizationID = &f.acme
		if _, err := f.svc.CreatePolicy(f.ctx, orgAdmin, c.in); !invalid(err, c.field) {
			t.Errorf("case %d: %v", i, err)
		}
	}

	// An organization adds its own, with monitoring.manage there.
	p := f.policy(orgAdmin, PolicyInput{OrganizationID: &f.acme, Name: "Acme: logins", Kind: KindLog, CheckName: ref("failed_signins"),
		Threshold: ref(5), Minutes: 2, Severity: SeverityCritical})
	if p.Kind != KindLog || *p.CheckName != "failed_signins" || *p.Threshold != 5 || p.Minutes != 2 {
		t.Fatalf("%+v", p)
	}
	// A detection that does not count takes neither threshold nor minutes.
	q := f.policy(orgAdmin, PolicyInput{OrganizationID: &f.acme, Name: "Acme: clears", Kind: KindLog, CheckName: ref("log_cleared"),
		Threshold: ref(9), Minutes: 99, Severity: SeverityWarning})
	if q.Threshold != nil || q.Minutes != 1 {
		t.Fatalf("%+v", q)
	}

	// An alert of a log policy is not resolved by the measurements' evaluation,
	// until its policy changes its condition.
	d := f.device(f.acme, f.hq, "pc", 0)
	f.exec(`INSERT INTO alerts (policy_id, device_id, name, kind, check_name, threshold, minutes, severity, detail, value, last_value, last_match_at)
		VALUES ($1, $2, 'Acme: logins', 'log', 'failed_signins', 5, 2, 'critical', 'x', 7, 7, now())`, p.ID, d)
	f.evaluate()
	if a := f.alertOn(d, "Acme: logins"); a == nil || a.Kind != KindLog || a.CheckName == nil || *a.CheckName != "failed_signins" || a.Status != StatusOpen {
		t.Fatalf("%+v", a)
	}
	if _, err := f.svc.UpdatePolicy(f.ctx, orgAdmin, p.ID, PolicyPatch{Threshold: ref(6)}); err != nil {
		t.Fatal(err)
	}
	if n := f.count(`SELECT count(*) FROM alerts WHERE policy_id = $1 AND resolution = 'policy_changed'`, p.ID); n != 1 {
		t.Fatalf("%d resolved as policy_changed", n)
	}
	if _, err := f.svc.UpdatePolicy(f.ctx, orgAdmin, p.ID, PolicyPatch{CheckName: ref("nope")}); !invalid(err, "checkName") {
		t.Fatalf("%v", err)
	}
}
