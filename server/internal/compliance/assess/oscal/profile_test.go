package oscal

import (
	"bytes"
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/assess/report"
)

const profileSchema = "testdata/oscal_profile_schema.json"
const resultsSchema = "testdata/oscal_assessment_results_schema.json"

func TestProfilesValidateAgainstNIST(t *testing.T) {
	for _, name := range []string{"nist-800-171r2", "cmmc-l2", "cmmc-l1"} {
		in := fromPack(t, name)
		b, err := Profile(in)
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		t.Run(name, func(t *testing.T) { validate(t, profileSchema, b) })
		if !strings.Contains(string(b), CatalogFileName(in.Key, in.Version)) {
			t.Errorf("%s: the profile does not import its catalog file", name)
		}
		if got := strings.Count(string(b), `"`+ControlID(in.Key, "")); got != len(in.Requirements) {
			t.Errorf("%s: %d control ids for %d requirements", name, got, len(in.Requirements))
		}
	}
	if _, err := Profile(CatalogInput{Key: "x", Version: "1", Title: "t"}); !errors.Is(err, ErrEmptyCatalog) {
		t.Errorf("%v", err)
	}
}

func TestProfileCarriesTheLevelAndIsStable(t *testing.T) {
	in := fromPack(t, "cmmc-l2")
	in.Requirements[0].Level, in.Requirements[1].Level = "1", "2"
	a, err := Profile(in)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := Profile(in)
	if !bytes.Equal(a, b) {
		t.Error("the same framework gave different files")
	}
	validate(t, profileSchema, a)
	if !strings.Contains(string(a), `"name": "level"`) {
		t.Error("no level property")
	}
}

func withObjectives() *report.Report {
	r := sample()
	r.Requirements[0].Title = "Limit system access"
	r.Requirements[0].Objectives = []report.Objective{{ID: "a", Determination: "met"}, {ID: "b", Determination: "not_met"}, {ID: "c", Determination: "not_assessed"}}
	r.Requirements[1].Objectives = []report.Objective{{ID: "*", Determination: "not_applicable"}}
	return r
}

func TestResultsValidateAgainstNIST(t *testing.T) {
	b, err := Results(withObjectives())
	if err != nil {
		t.Fatal(err)
	}
	validate(t, resultsSchema, b)
	s := string(b)
	for _, want := range []string{`"target-id": "sp800-171r2_3.1.1_obj.a"`, `"target-id": "sp800-171r2_3.1.1_obj.b"`, `"type": "statement-id"`,
		`"state": "not-satisfied"`, "1 objective(s) met, 1 not met, 1 not applicable, 1 without a determination"} {
		if !strings.Contains(s, want) {
			t.Errorf("the results lack %s", want)
		}
	}
	if strings.Contains(s, "_obj.c") {
		t.Error("an undetermined objective has a finding")
	}
	if strings.Contains(strings.ToLower(s), "compliant") || strings.Contains(strings.ToLower(s), "certified") {
		t.Error("forbidden wording in the export")
	}
	a, _ := Results(withObjectives())
	if !bytes.Equal(a, b) {
		t.Error("an export of the same assessment changed")
	}
}

func TestResultsWithNoDeterminationValidate(t *testing.T) {
	b, err := Results(sample())
	if err != nil {
		t.Fatal(err)
	}
	validate(t, resultsSchema, b)
	if strings.Contains(string(b), `"findings"`) {
		t.Error("findings with nothing determined")
	}
}
