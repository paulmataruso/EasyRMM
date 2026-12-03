package oscal

import (
	"bytes"
	"encoding/json"
	"errors"
	"io/fs"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/compliance/content"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/packs"
)

const catalogSchema = "testdata/oscal_catalog_schema.json"

// fromPack reads a shipped pack the way the export reads the stored one.
func fromPack(t *testing.T, name string) CatalogInput {
	t.Helper()
	b, err := fs.ReadFile(content.FS, "packs/"+name+".json")
	if err != nil {
		t.Fatal(err)
	}
	f, err := packs.Parse(b)
	if err != nil {
		t.Fatal(err)
	}
	in := CatalogInput{Key: f.Framework.Key, Version: f.Framework.Version, Title: f.Framework.Title, Publisher: f.Framework.Publisher,
		Note: "test", Generated: time.Date(2026, 12, 3, 12, 0, 0, 0, time.UTC)}
	for _, r := range f.Requirements {
		q := CatalogRequirement{ID: r.ReqID, Title: r.TitleOwn}
		if r.TextFull != nil {
			q.Text = *r.TextFull
		}
		for _, k := range []string{"family", "series", "category"} {
			if g, ok := r.Flags[k].(string); ok {
				q.Group = g
				break
			}
		}
		in.Requirements = append(in.Requirements, q)
	}
	for _, o := range f.Objectives {
		in.Objectives = append(in.Objectives, CatalogObjective{ReqID: o.ReqID, ObjID: o.ObjID, Text: o.Text})
	}
	return in
}

// 800-171 with its text and objectives; CSF 2.0 by category; HIPAA, whose ids hold parentheses; and one
// framework without groups at all.
func TestCatalogsValidateAgainstNIST(t *testing.T) {
	for _, name := range []string{"nist-800-171r2", "cmmc-l2", "nist-csf-2", "nist-800-53r5", "hipaa-security", "cis-xref"} {
		b, err := Catalog(fromPack(t, name))
		if err != nil {
			t.Fatalf("%s: %v", name, err)
		}
		t.Run(name, func(t *testing.T) { validate(t, catalogSchema, b) })
		var m map[string]map[string]any
		if err := json.Unmarshal(b, &m); err != nil {
			t.Fatal(err)
		}
		if m["catalog"]["metadata"].(map[string]any)["oscal-version"] != Version {
			t.Errorf("%s: not the pinned version", name)
		}
	}
	in := fromPack(t, "nist-800-171r2")
	for i := range in.Requirements {
		in.Requirements[i].Group = ""
	}
	b, err := Catalog(in)
	if err != nil {
		t.Fatal(err)
	}
	validate(t, catalogSchema, b)
}

func TestCatalogHoldsTheRequirementsTextAndObjectives(t *testing.T) {
	b, err := Catalog(fromPack(t, "nist-800-171r2"))
	if err != nil {
		t.Fatal(err)
	}
	s := string(b)
	// The ids are the ones the SSP and the POA&M name, and the objectives are NIST's.
	for _, want := range []string{`"id": "sp800-171r2_3.1.1"`, `"id": "sp800-171r2_3.1.1_obj.a"`, `"value": "3.1.8[b]"`,
		"the defined means of limiting unsuccessful logon attempts is implemented.", "Limit system access to authorized users"} {
		if !strings.Contains(s, want) {
			t.Errorf("the catalog lacks %s", want)
		}
	}
	// One part per objective, and one for each requirement that has a list of them (297 and 87).
	if n := strings.Count(s, `"name": "assessment-objective"`); n != 297+87 {
		t.Errorf("%d objective parts", n)
	}
	if strings.Contains(strings.ToLower(s), "compliant") {
		t.Error("forbidden wording in the export")
	}
}

func TestCatalogIsStableAndRefusesCollisions(t *testing.T) {
	in := fromPack(t, "nist-csf-2")
	a, _ := Catalog(in)
	b, _ := Catalog(in)
	if !bytes.Equal(a, b) {
		t.Error("the same framework gave different files")
	}
	in.Requirements = append(in.Requirements, CatalogRequirement{ID: "GV.OC-01", Title: "again"})
	if _, err := Catalog(in); err == nil || !strings.Contains(err.Error(), "share the control id") {
		t.Errorf("%v", err)
	}
	if _, err := Catalog(CatalogInput{Key: "x", Version: "1", Title: "t"}); !errors.Is(err, ErrEmptyCatalog) {
		t.Errorf("%v", err)
	}
}

func TestControlIDsAreTokens(t *testing.T) {
	for in, want := range map[string]string{
		"164.312(a)(1)":    "hipaa_164.312.a.1",
		"AC.L2-3.1.1":      "hipaa_AC.L2-3.1.1",
		"1":                "hipaa_1",
		"(odd)":            "hipaa_odd",
		"CC6.1":            "hipaa_CC6.1",
		"with space/slash": "hipaa_with.space.slash",
	} {
		if got := ControlID("hipaa", in); got != want {
			t.Errorf("%q: %q, want %q", in, got, want)
		}
	}
	if got := ControlID("nist-800-171r2", "3.1.1"); got != ControlPrefix+"3.1.1" {
		t.Errorf("%q", got)
	}
}
