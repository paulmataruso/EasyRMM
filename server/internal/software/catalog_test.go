package software

import (
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
)

func TestEvaluate(t *testing.T) {
	jq := []Installed{{Name: "JQ", Version: "1.6"}}
	cases := []struct {
		name                        string
		action, constraint          string
		have                        []Installed
		wantAction, wantVer, wantSt string
	}{
		{"install absent", ActionInstall, "", nil, jobs.ActionInstall, "", StatusPending},
		{"install pinned", ActionInstall, "1.7", nil, jobs.ActionInstall, "1.7", StatusPending},
		{"install present, any case", ActionInstall, "", jq, "", "", StatusCompliant},
		{"remove present", ActionRemove, "", jq, jobs.ActionUninstall, "", StatusPending},
		{"remove absent", ActionRemove, "", nil, "", "", StatusCompliant},
		{"update absent", ActionUpdate, "", nil, "", "", StatusCompliant},
		{"update newest", ActionUpdate, "", jq, jobs.ActionUpgrade, "", StatusUnknown},
		{"update pinned met", ActionUpdate, "1.6", jq, "", "", StatusCompliant},
		{"update pinned unmet", ActionUpdate, "1.7", jq, jobs.ActionInstall, "1.7", StatusPending},
	}
	for _, c := range cases {
		d := Evaluate(c.action, jobs.ManagerSystem, "jq", c.constraint, c.have)
		if d.Status != c.wantSt {
			t.Errorf("%s: status %q, want %q", c.name, d.Status, c.wantSt)
		}
		switch {
		case c.wantAction == "" && d.Action != nil:
			t.Errorf("%s: unexpected action %+v", c.name, d.Action)
		case c.wantAction != "" && (d.Action == nil || d.Action.Action != c.wantAction || d.Action.Version != c.wantVer || d.Action.Package != "jq"):
			t.Errorf("%s: action %+v, want %s %s", c.name, d.Action, c.wantAction, c.wantVer)
		}
	}
}

func TestEntryInputCheck(t *testing.T) {
	good := EntryInput{Name: " Firefox ", Identifier: "Mozilla.Firefox", Source: SourceWinget}
	if err := good.check(); err != nil || good.Name != "Firefox" {
		t.Fatalf("good entry: %v %q", err, good.Name)
	}
	bad := []EntryInput{
		{Name: "", Identifier: "jq", Source: SourceApt},
		{Name: "x", Identifier: "jq", Source: "brew"},
		{Name: "x", Identifier: "jq; rm -rf /", Source: SourceApt},
		{Name: "x", Identifier: "-jq", Source: SourceDnf},
		{Name: "x", Identifier: "jq", Source: SourceApt, VersionConstraint: "1 2"},
	}
	for i, in := range bad {
		err := in.check()
		if e, ok := apperr.As(err); !ok || len(e.Fields) == 0 {
			t.Errorf("bad entry %d accepted: %v", i, err)
		}
	}
}

func TestPolicyInputCheck(t *testing.T) {
	id := uuid.New()
	ok := []PolicyInput{
		{CatalogEntryID: id, Scope: ScopeOrg, Action: ActionInstall, SiteID: &id},
		{CatalogEntryID: id, Scope: ScopeSite, Action: ActionRemove, SiteID: &id},
		{CatalogEntryID: id, Scope: ScopeGroup, Action: ActionUpdate, SiteID: &id, GroupID: &id},
	}
	for i, in := range ok {
		if err := in.check(); err != nil {
			t.Errorf("policy %d: %v", i, err)
		}
	}
	if err := ok[0].check(); err != nil {
		t.Errorf("policy 0 recheck: %v", err)
	}
	if ok[0].SiteID != nil {
		t.Error("an organization policy keeps its site")
	}
	for i, in := range []PolicyInput{
		{Scope: ScopeOrg, Action: ActionInstall},
		{CatalogEntryID: id, Scope: ScopeSite, Action: ActionInstall},
		{CatalogEntryID: id, Scope: ScopeGroup, Action: ActionInstall, SiteID: &id},
		{CatalogEntryID: id, Scope: "all", Action: ActionInstall},
		{CatalogEntryID: id, Scope: ScopeOrg, Action: "run"},
	} {
		if err := in.check(); err == nil {
			t.Errorf("bad policy %d accepted", i)
		}
	}
}
