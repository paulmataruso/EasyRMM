package oscal

import (
	"bytes"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess/report"
)

const planSchema = "testdata/oscal_assessment_plan_schema.json"

func TestPlanValidatesAgainstNIST(t *testing.T) {
	r := withObjectives()
	r.Framework, r.Version, r.Assessor = "NIST SP 800-171", "r2", "Tess Assessor"
	r.Scope = []report.ScopeItem{
		{Name: "HQ-FS1", Kind: "computer", Category: "CUI asset", Reason: "Holds the contract files"},
		{Name: "Workstations", Kind: "group", Category: "Security protection asset"},
		{Name: "HQ-FS2", Kind: "computer", Category: "CUI asset"},
	}
	b, err := Plan(r)
	if err != nil {
		t.Fatal(err)
	}
	validate(t, planSchema, b)
	s := string(b)
	for _, want := range []string{`"control-id": "sp800-171r2_3.1.1"`, `"href": "ssp.oscal.json"`, "Tess Assessor", "Holds the contract files", "Workstations (group)"} {
		if !strings.Contains(s, want) {
			t.Errorf("the plan lacks %s", want)
		}
	}
	if strings.Contains(strings.ToLower(s), "compliant") || strings.Contains(strings.ToLower(s), "certified") {
		t.Error("forbidden wording in the export")
	}
	if again, _ := Plan(r); !bytes.Equal(again, b) {
		t.Error("an export of the same assessment changed")
	}
}

func TestPlanWithNoScopeValidates(t *testing.T) {
	r := sample()
	r.Scope = nil
	b, err := Plan(r)
	if err != nil {
		t.Fatal(err)
	}
	validate(t, planSchema, b)
	if strings.Contains(string(b), "assessment-subjects") {
		t.Error("subjects with no scope")
	}
}

func TestResultsImportThePlanTheBundleCarries(t *testing.T) {
	b, err := Results(sample())
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(b), `"href": "`+PlanFileName+`"`) {
		t.Error("the results do not name the plan file")
	}
}
