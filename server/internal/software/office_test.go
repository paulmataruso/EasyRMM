package software

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/office"
)

func ltsc(mut func(*office.Request)) *office.Request {
	r := &office.Request{Products: []string{"ProPlus2024Volume"}, Languages: []string{"en-us"}, Edition: "64",
		Activation: office.Activation{Mode: office.ModeKMS}, AcceptEULA: true}
	if mut != nil {
		mut(r)
	}
	return r
}

func TestOfficeEntryRules(t *testing.T) {
	good := EntryInput{Name: "Office", Identifier: "Office LTSC 2024 Pro Plus (64-bit)", Source: SourceOffice, Office: ltsc(nil)}
	if err := good.check(); err != nil {
		t.Fatalf("good entry refused: %v", err)
	}
	if good.Office.RemoveOld != office.RemoveNone || good.Office.Channel == "" {
		t.Errorf("choice not normalized: %+v", good.Office)
	}
	cases := []struct {
		name string
		in   EntryInput
		key  string
		text string
	}{
		{"closeApps", EntryInput{Name: "n", Identifier: "Office", Source: SourceOffice, Office: ltsc(func(r *office.Request) { r.CloseApps = true })}, "office.closeApps", "cannot close open Office apps"},
		{"removeOld msi", EntryInput{Name: "n", Identifier: "Office", Source: SourceOffice, Office: ltsc(func(r *office.Request) { r.RemoveOld = office.RemoveMSI })}, "office.removeOld", "cannot remove other Office versions"},
		{"removeOld both", EntryInput{Name: "n", Identifier: "Office", Source: SourceOffice, Office: ltsc(func(r *office.Request) { r.RemoveOld = office.RemoveBoth })}, "office.removeOld", "cannot remove"},
		{"no licence acceptance", EntryInput{Name: "n", Identifier: "Office", Source: SourceOffice, Office: ltsc(func(r *office.Request) { r.AcceptEULA = false })}, "office.acceptEula", "licence"},
		{"no choice", EntryInput{Name: "n", Identifier: "Office", Source: SourceOffice}, "office", "Choose what to install"},
		{"no name", EntryInput{Name: "n", Identifier: "", Source: SourceOffice, Office: ltsc(nil)}, "identifier", "short name"},
		{"version constraint", EntryInput{Name: "n", Identifier: "Office", Source: SourceOffice, VersionConstraint: "1.2", Office: ltsc(nil)}, "versionConstraint", "Office options"},
		{"bad product", EntryInput{Name: "n", Identifier: "Office", Source: SourceOffice, Office: ltsc(func(r *office.Request) { r.Products = []string{"nope"} })}, "office.products", ""},
	}
	for _, c := range cases {
		err := c.in.check()
		e, ok := apperr.As(err)
		if !ok || !strings.Contains(e.Fields[c.key], c.text) || e.Fields[c.key] == "" {
			t.Errorf("%s: %v", c.name, err)
		}
	}
}

func TestEvaluateOffice(t *testing.T) {
	req := *ltsc(nil)
	cases := []struct {
		action        string
		present, size int
		want          string
		status        string
	}{
		{ActionInstall, 0, 1, "install", StatusPending},
		{ActionInstall, 1, 1, "", StatusCompliant},
		{ActionInstall, 1, 2, "install", StatusPending},
		{ActionRemove, 1, 1, "uninstall", StatusPending},
		{ActionRemove, 0, 1, "", StatusCompliant},
		{ActionUpdate, 0, 1, "", StatusCompliant},
		{ActionUpdate, 1, 1, "update", StatusUnknown},
	}
	for _, c := range cases {
		d := EvaluateOffice(c.action, req, c.present, c.size)
		got := ""
		if d.Action != nil {
			got = d.Action.Action
			if d.Action.Manager != jobs.ManagerOffice || d.Action.Office == nil {
				t.Errorf("%+v: not an office action", c)
			}
		}
		if got != c.want || d.Status != c.status {
			t.Errorf("%+v: got %q %s", c, got, d.Status)
		}
	}
}

// Software.Office is a pointer: two policy runs with the same choice must group
// into one job, and different choices must not.
func TestOfficeGroupKeyComparesContent(t *testing.T) {
	a := EvaluateOffice(ActionInstall, *ltsc(nil), 0, 1).Action
	b := EvaluateOffice(ActionInstall, *ltsc(nil), 0, 1).Action
	if a.Office == b.Office {
		t.Fatal("test needs distinct pointers")
	}
	if keyOf(*a) != keyOf(*b) {
		t.Error("equal choices got different keys")
	}
	c := EvaluateOffice(ActionInstall, *ltsc(func(r *office.Request) { r.Languages = []string{"de-de"} }), 0, 1).Action
	if keyOf(*a) == keyOf(*c) {
		t.Error("different choices share a key")
	}
	plain := jobs.Software{Action: "install", Manager: "winget", Package: "x"}
	if keyOf(plain) != keyOf(jobs.Software{Action: "install", Manager: "winget", Package: "x"}) {
		t.Error("plain software keys differ")
	}
}

func TestOfficeInventoryNames(t *testing.T) {
	got := officeInventoryNames([]string{"O365ProPlusRetail", "VisioProRetail", "ProjectProRetail", "VisioPro2024Volume", "unknown"})
	want := []string{"microsoft 365 apps for enterprise", "microsoft visio -", "microsoft project -", "visio ltsc professional 2024"}
	if strings.Join(got, "|") != strings.Join(want, "|") {
		t.Errorf("got %v", got)
	}
}
