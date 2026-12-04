package packs_test

import (
	"io/fs"
	"regexp"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/compliance"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/content"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/library"
	"github.com/paulmataruso/easyrmm/server/internal/compliance/packs"
)

func linuxLibrary(t *testing.T) map[string]compliance.Control {
	t.Helper()
	b, err := fs.ReadFile(content.FS, "controls/linux.json")
	if err != nil {
		t.Fatal(err)
	}
	f, err := library.Parse(b)
	if err != nil {
		t.Fatal(err)
	}
	m := map[string]compliance.Control{}
	for _, c := range f.Controls {
		m[c.ID] = c
	}
	return m
}

func profile(t *testing.T, key string) packs.Profile {
	t.Helper()
	for _, p := range pack(t, "profiles").Profiles {
		if p.Key == key {
			return p
		}
	}
	t.Fatalf("no profile %s", key)
	return packs.Profile{}
}

// The two Linux baselines hold the whole Linux library except the other family's mandatory access
// control; they never say the other family's checks apply.
func TestLinuxBaselinesByFamily(t *testing.T) {
	lib := linuxLibrary(t)
	cases := []struct {
		key       string
		family    string
		absent    []string
		mustCover []string
	}{
		{"linux-debian-ubuntu-baseline", "debian", []string{"linux.mac.selinux-mode", "linux.mac.selinux-config"}, []string{"linux.mac.apparmor", "linux.mac.enabled"}},
		{"linux-rhel-baseline", "rhel", []string{"linux.mac.apparmor", "linux.mac.apparmor-profiles"}, []string{"linux.mac.selinux-mode", "linux.mac.enabled"}},
	}
	for _, c := range cases {
		p := profile(t, c.key)
		if !strings.Contains(string(p.Platform), `"`+c.family+`"`) || !strings.Contains(string(p.Platform), `"linux"`) || p.FrameworkKey != nil {
			t.Errorf("%s: platform %s", c.key, p.Platform)
		}
		in := map[string]bool{}
		for _, pc := range p.Controls {
			if _, ok := lib[pc.ControlID]; !ok {
				t.Errorf("%s: unknown control %s", c.key, pc.ControlID)
			}
			if in[pc.ControlID] {
				t.Errorf("%s: %s listed twice", c.key, pc.ControlID)
			}
			in[pc.ControlID] = true
		}
		for _, id := range c.absent {
			if in[id] {
				t.Errorf("%s holds %s", c.key, id)
			}
		}
		for _, id := range c.mustCover {
			if !in[id] {
				t.Errorf("%s misses %s", c.key, id)
			}
		}
		if len(in) != len(lib)-len(c.absent) {
			t.Errorf("%s: %d controls, want %d", c.key, len(in), len(lib)-len(c.absent))
		}
	}
}

// A control that changes the computer carries the warning of its tier, and the tiers that can lock an
// operator out or stop a service are the ones that ask for the typed agreement. A report-only control
// offers no fix.
func TestLinuxBaselineFixesCarryTheirWarnings(t *testing.T) {
	lib := linuxLibrary(t)
	for _, key := range []string{"linux-debian-ubuntu-baseline", "linux-rhel-baseline"} {
		for _, pc := range profile(t, key).Controls {
			c := lib[pc.ControlID]
			switch c.RiskTier {
			case compliance.TierReport:
				if c.ApplySupported {
					t.Errorf("%s: report-only %s offers a fix", key, c.ID)
				}
			case compliance.TierReversible, compliance.TierWorkflow, compliance.TierDangerous:
				want := "warn." + strings.ToLower(c.RiskTier) + ".v1"
				if c.ApplySupported && c.WarningID != want {
					t.Errorf("%s: %s is %s with warning %q, want %q", key, c.ID, c.RiskTier, c.WarningID, want)
				}
			}
		}
	}
}

// The STIG packs for Linux: rule ids only, the right id form, our own titles, mappings to controls that
// exist and are Linux controls, the attributed source named, and every unmapped rule said to be unchecked.
func TestLinuxSTIGPacks(t *testing.T) {
	lib := linuxLibrary(t)
	srcs := sources(t)
	cases := []struct {
		name    string
		idForm  *regexp.Regexp
		version string
		minReqs int
		minMap  int
	}{
		{"stig-ubuntu-2404", regexp.MustCompile(`^UBTU-24-\d{6}$`), "V1R6", 150, 40},
		{"stig-rhel-9", regexp.MustCompile(`^RHEL-09-\d{6}$`), "V2R10", 400, 80},
		{"stig-ubuntu-2204", regexp.MustCompile(`^UBTU-22-\d{6}$`), "V2R8", 150, 40},
		{"stig-rhel-8", regexp.MustCompile(`^RHEL-08-\d{6}$`), "V2R9", 300, 70},
	}
	for _, c := range cases {
		f := pack(t, c.name)
		if f.Pack.Kind != "framework" || f.Pack.LicenceClass != compliance.ClassAttributionRequired || f.Pack.SourceID != "complianceascode-content" {
			t.Errorf("%s: header %+v", c.name, f.Pack)
		}
		if srcs["complianceascode-content"] != compliance.ClassAttributionRequired || srcs[f.Framework.SourceID] != compliance.ClassPublicDomain {
			t.Errorf("%s: sources %v", c.name, srcs)
		}
		if f.Framework.TextPolicy != packs.TextIDs || f.Framework.Version != c.version {
			t.Errorf("%s: framework %+v", c.name, f.Framework)
		}
		if len(f.Requirements) < c.minReqs || len(f.Mappings) < c.minMap {
			t.Errorf("%s: %d requirements, %d mappings", c.name, len(f.Requirements), len(f.Mappings))
		}
		mapped := map[string]bool{}
		for _, m := range f.Rows() {
			mapped[m.ReqID] = true
			if m.Relation != compliance.RelRelated || m.ObjID != nil || m.Licence != compliance.ClassAttributionRequired || m.Prov.DerivedFromContent || m.Prov.Author == "" || len(m.Prov.Sources) != 2 {
				t.Errorf("%s: mapping %s to %s: %+v", c.name, m.ReqID, m.ControlID, m.Prov)
			}
			if _, ok := lib[m.ControlID]; !ok {
				t.Errorf("%s: %s maps to %s, which is not a Linux control", c.name, m.ReqID, m.ControlID)
			}
		}
		seen := map[string]bool{}
		for _, r := range f.Requirements {
			if !c.idForm.MatchString(r.ReqID) || seen[r.ReqID] || r.TextFull != nil || r.Weight != nil || !strings.HasPrefix(r.TitleOwn, "Rule "+r.ReqID+": ") {
				t.Errorf("%s: %+v", c.name, r)
			}
			seen[r.ReqID] = true
			if cat, _ := r.Flags["stig_category"].(string); cat != "CAT I" && cat != "CAT II" && cat != "CAT III" {
				t.Errorf("%s %s: category %v", c.name, r.ReqID, r.Flags["stig_category"])
			}
			if r.Class != compliance.ReqTechnical || mapped[r.ReqID] == r.NoCheckYet() {
				t.Errorf("%s %s: class %s, mapped %v, no_check_yet %v", c.name, r.ReqID, r.Class, mapped[r.ReqID], r.NoCheckYet())
			}
		}
	}
}

// ANSSI-BP-028 is held as numbers and headings only, from its own open-licence source, mapped as related.
func TestANSSIPack(t *testing.T) {
	f := pack(t, "anssi-bp-028")
	srcs := sources(t)
	if f.Pack.SourceID != "anssi-bp-028" || srcs["anssi-bp-028"] != compliance.ClassAttributionRequired || f.Framework.TextPolicy != packs.TextTitles || len(f.Requirements) != 80 {
		t.Fatalf("%+v %v %d", f.Pack, srcs["anssi-bp-028"], len(f.Requirements))
	}
	re := regexp.MustCompile(`^R\d{1,2}$`)
	lib := linuxLibrary(t)
	for _, r := range f.Requirements {
		if !re.MatchString(r.ReqID) || r.TextFull != nil || r.TitleOwn == "" || len(r.TitleOwn) > 80 {
			t.Errorf("%+v", r)
		}
	}
	if len(f.Mappings) == 0 {
		t.Error("nothing mapped")
	}
	for _, m := range f.Rows() {
		if _, ok := lib[m.ControlID]; !ok || m.Relation != compliance.RelRelated {
			t.Errorf("%+v", m)
		}
	}
}

// The Linux STIG packs and profiles pass the whole content check, for a commercial build too: nothing
// in them needs a review before release.
func TestLinuxPacksPassTheBuildCheck(t *testing.T) {
	for _, edition := range []string{compliance.EditionDev, compliance.EditionCommercial} {
		for _, e := range packs.Lint(content.FS, edition) {
			if strings.Contains(e.Error(), "stig-") || strings.Contains(e.Error(), "anssi-") || strings.Contains(e.Error(), "pack profiles") {
				t.Errorf("%s: %v", edition, e)
			}
		}
	}
}
