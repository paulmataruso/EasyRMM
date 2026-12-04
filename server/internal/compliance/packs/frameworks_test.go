package packs_test

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/content"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/packs"
)

// A requirement with objectives is decided by them, so a scan result mapped to the whole requirement
// would never count. The check refuses it.
func TestSatisfiesMappingNeedsAnObjectiveWhereThereAreObjectives(t *testing.T) {
	i, srcs := idx(t), sources(t)
	f := pack(t, "nist-800-171r2")
	f.Mappings = append(f.Mappings, packs.Mapping{ReqID: "3.1.8", ControlIDs: []string{"win.accounts.lockout-threshold"}, Relation: compliance.RelSatisfies})
	if errs := packs.Validate(f, i, srcs, compliance.EditionDev); !errsHave(errs, "name the objective") {
		t.Errorf("%v", errs)
	}
	f = pack(t, "nist-800-171r2")
	f.Objectives = append(f.Objectives, packs.Objective{ReqID: "3.1.8", ObjID: "b", Text: "x"})
	if errs := packs.Validate(f, i, srcs, compliance.EditionDev); !errsHave(errs, "listed twice") {
		t.Errorf("%v", errs)
	}
}

// NIST SP 800-171A: the assessment objectives are in the 800-171 and CMMC Level 2 packs as NIST wrote
// them, and every scan-decided mapping names the objective it decides.
func TestAssessmentObjectives(t *testing.T) {
	for _, name := range []string{"nist-800-171r2", "cmmc-l2"} {
		f := pack(t, name)
		if len(f.Objectives) != 297 {
			t.Errorf("%s: %d objectives, want 297", name, len(f.Objectives))
		}
		with := map[string]int{}
		for _, o := range f.Objectives {
			with[o.ReqID]++
			if o.Text == "" || len(o.Methods) == 0 || strings.Contains(o.Text, "  ") || strings.Contains(o.Text, "NIST SP") {
				t.Errorf("%s %s[%s]: %+v", name, o.ReqID, o.ObjID, o)
			}
		}
		if len(with) != 87 {
			t.Errorf("%s: objectives for %d requirements, want 87 (the other 23 have one unlettered objective)", name, len(with))
		}
		for _, m := range f.Mappings {
			if m.Relation != compliance.RelRelated && m.ObjID == nil && with[m.ReqID] > 0 {
				t.Errorf("%s: %s is mapped to the whole requirement", name, m.ReqID)
			}
		}
	}
	f := pack(t, "nist-800-171r2")
	have := map[string]string{}
	for _, o := range f.Objectives {
		have[o.ReqID+"["+o.ObjID+"]"] = o.Text
	}
	for k, want := range map[string]string{
		"3.1.1[a]":  "authorized users are identified.",
		"3.1.8[b]":  "the defined means of limiting unsuccessful logon attempts is implemented.",
		"3.13.6[a]": "network communications traffic is denied by default.",
		"3.14.7[b]": "unauthorized use of the system is identified.",
	} {
		if have[k] != want {
			t.Errorf("%s: %q", k, have[k])
		}
	}
	// A scan decides an objective only where a control directly shows it; a requirement's other
	// objectives stay with the assessor.
	sat := map[string]bool{}
	for _, m := range f.Mappings {
		if m.Relation == compliance.RelSatisfies && m.ObjID != nil {
			sat[m.ReqID] = true
		}
	}
	if len(sat) == 0 || len(sat) > 25 {
		t.Errorf("%d requirements have a scan-decided objective", len(sat))
	}
}

// The added framework packs (ADR-0078): NIST SP 800-53 Rev. 5 moderate, CSF 2.0 and the SOC 2
// criteria. A control with no real mapping is a manual item, never a guess.
var technicalSchemes = map[string]bool{"essential-eight-indicative": true, "cyber-essentials-indicative": true}

func TestFrameworkPacks(t *testing.T) {
	cases := []struct {
		name   string
		reqs   int
		idForm func(string) bool
		review string
		class  compliance.Class
	}{
		{"nist-800-53r5", 177, func(id string) bool { return len(id) >= 4 && id[2] == '-' }, compliance.ReviewNone, compliance.ClassPublicDomain},
		{"nist-csf-2", 106, func(id string) bool { return len(id) == 8 && id[2] == '.' && id[5] == '-' }, compliance.ReviewNone, compliance.ClassPublicDomain},
		{"soc2-tsc-indicative", 38, func(id string) bool { return strings.ContainsRune(id, '.') }, compliance.ReviewNeeded, compliance.ClassOriginal},
		{"pci-dss-4-indicative", 63, func(id string) bool { return strings.ContainsRune(id, '.') }, compliance.ReviewNeeded, compliance.ClassOriginal},
		{"iso-27001-2022-indicative", 123, func(id string) bool {
			return strings.HasPrefix(id, "A.") || (id[0] >= '4' && id[0] <= '9') || strings.HasPrefix(id, "10.")
		}, compliance.ReviewNeeded, compliance.ClassOriginal},
		{"essential-eight-indicative", 32, func(id string) bool { return strings.HasPrefix(id, "E8-") }, compliance.ReviewNeeded, compliance.ClassOriginal},
		{"cyber-essentials-indicative", 22, func(id string) bool { return strings.HasPrefix(id, "CE-") }, compliance.ReviewNeeded, compliance.ClassOriginal},
	}
	for _, c := range cases {
		f := pack(t, c.name)
		if len(f.Requirements) != c.reqs {
			t.Errorf("%s: %d requirements, want %d", c.name, len(f.Requirements), c.reqs)
		}
		if f.Pack.ReviewState != c.review || f.Pack.LicenceClass != c.class || f.Framework.TextPolicy != packs.TextTitles {
			t.Errorf("%s: review %s, class %s, policy %s", c.name, f.Pack.ReviewState, f.Pack.LicenceClass, f.Framework.TextPolicy)
		}
		mapped := map[string]int{}
		for _, m := range f.Mappings {
			mapped[m.ReqID]++
			if m.Relation != compliance.RelRelated || m.ObjID != nil || len(m.ControlIDs) == 0 {
				t.Errorf("%s: mapping %s; a framework view maps as related only", c.name, m.ReqID)
			}
		}
		seen := map[string]bool{}
		for _, r := range f.Requirements {
			if !c.idForm(r.ReqID) || seen[r.ReqID] || r.TextFull != nil || r.Weight != nil || r.TitleOwn == "" || len(r.TitleOwn) > 80 {
				t.Errorf("%s: %+v", c.name, r)
			}
			seen[r.ReqID] = true
			switch r.Class {
			case compliance.ReqOrganisational:
				if mapped[r.ReqID] > 0 || r.NoCheckYet() {
					t.Errorf("%s %s: an organisational item has a mapping or no_check_yet", c.name, r.ReqID)
				}
			case compliance.ReqPartly:
				if mapped[r.ReqID] == 0 {
					t.Errorf("%s %s: partly, with no control", c.name, r.ReqID)
				}
			case compliance.ReqTechnical:
				if mapped[r.ReqID] > 0 || !r.NoCheckYet() {
					t.Errorf("%s %s: a technical item without a check says no_check_yet and has no mapping", c.name, r.ReqID)
				}
			}
		}
		// Most items of the management standards are for a person to attest; the technical schemes
		// (Essential Eight, Cyber Essentials) are mostly about settings, so more of them map.
		limit := c.reqs / 2
		if technicalSchemes[c.name] {
			limit = c.reqs
		}
		if len(mapped) == 0 || len(mapped) > limit {
			t.Errorf("%s: %d of %d requirements mapped; most of these are for a person to attest", c.name, len(mapped), c.reqs)
		}
	}
}

func TestBaselineAndCSFShape(t *testing.T) {
	f := pack(t, "nist-800-53r5")
	fam := map[string]int{}
	for _, r := range f.Requirements {
		if r.Flags["baseline"] != "moderate" {
			t.Errorf("%s is not flagged as moderate", r.ReqID)
		}
		fam[r.Flags["family"].(string)]++
	}
	// The moderate baseline of SP 800-53B by family, base controls only (NIST's OSCAL profile of catalog 5.2.0).
	want := map[string]int{"AC": 17, "AT": 4, "AU": 11, "CA": 7, "CM": 12, "CP": 9, "IA": 10, "IR": 8, "MA": 6, "MP": 7, "PE": 16, "PL": 6, "PS": 9, "RA": 6, "SA": 11, "SC": 18, "SI": 11, "SR": 9}
	for k, n := range want {
		if fam[k] != n {
			t.Errorf("family %s has %d, want %d", k, fam[k], n)
		}
	}
	csf := pack(t, "nist-csf-2")
	fn := map[string]int{}
	for _, r := range csf.Requirements {
		fn[r.Flags["function"].(string)]++
	}
	for k, n := range map[string]int{"GV": 31, "ID": 21, "PR": 22, "DE": 11, "RS": 13, "RC": 8} {
		if fn[k] != n {
			t.Errorf("CSF function %s has %d, want %d", k, fn[k], n)
		}
	}
}

// SOC 2: AICPA's criteria are copyrighted. The pack names them by number with short wording of our
// own and holds no criterion text.
func TestSOC2PackQuotesNothing(t *testing.T) {
	f := pack(t, "soc2-tsc-indicative")
	for _, r := range f.Requirements {
		if len(strings.Fields(r.TitleOwn)) > 12 {
			t.Errorf("%s: %q is too long to be a short phrase", r.ReqID, r.TitleOwn)
		}
		if r.Flags["indicative"] != true {
			t.Errorf("%s is not marked indicative", r.ReqID)
		}
	}
	if !strings.Contains(f.Framework.Title, "indicative mapping by EasyRMM, not an audit criterion") {
		t.Errorf("title %q", f.Framework.Title)
	}
	if f.Pack.ReviewState != compliance.ReviewNeeded || f.Pack.ReviewRef != "" {
		t.Errorf("review %s %q", f.Pack.ReviewState, f.Pack.ReviewRef)
	}
	srcs, _ := content.ReadSources(content.FS)
	found := false
	for _, s := range srcs {
		if s.ID == "aicpa-tsc" {
			found = true
			if s.ReviewState != compliance.ReviewNeeded {
				t.Errorf("the AICPA source is %s", s.ReviewState)
			}
		}
	}
	if !found {
		t.Error("no AICPA source")
	}
}

// The later framework packs (PCI DSS and the ones after it): the standard's text is copyrighted, so a
// pack holds numbers and short titles of our own, says it is indicative, and holds its source back for
// review.
func TestRestrictedStandardPacksQuoteNothing(t *testing.T) {
	srcs, _ := content.ReadSources(content.FS)
	srcReview := map[string]string{}
	for _, s := range srcs {
		srcReview[s.ID] = s.ReviewState
	}
	for _, name := range []string{"pci-dss-4-indicative", "iso-27001-2022-indicative", "essential-eight-indicative", "cyber-essentials-indicative"} {
		f := pack(t, name)
		for _, r := range f.Requirements {
			if len(strings.Fields(r.TitleOwn)) > 12 || r.Flags["indicative"] != true {
				t.Errorf("%s %s: %+v", name, r.ReqID, r)
			}
		}
		if !strings.Contains(f.Framework.Title, "indicative mapping by EasyRMM, not an audit criterion") {
			t.Errorf("%s title %q", name, f.Framework.Title)
		}
		if f.Pack.ReviewState != compliance.ReviewNeeded || srcReview[f.Pack.SourceID] != compliance.ReviewNeeded {
			t.Errorf("%s: pack review %s, source review %q", name, f.Pack.ReviewState, srcReview[f.Pack.SourceID])
		}
	}
}
