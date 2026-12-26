package activedirectory

import (
	"encoding/json"
	"strings"
	"testing"
)

// Delete and move take a step-up; every change of an existing organizational
// unit goes through the refusal of built-ins and Domain Controllers.
func TestOrganizationalUnitChanges(t *testing.T) {
	c := catalog(t)
	for name, stepUp := range map[string]bool{"ou_create": false, "ou_rename": false, "ou_set": false, "ou_move": true, "ou_delete": true} {
		a, ok := c.Lookup("active_directory." + name)
		if !ok {
			t.Fatalf("no action %s", name)
		}
		if a.NeedsStepUp() != stepUp || !a.NeedsConfirm() {
			t.Errorf("%s: step-up %v, confirm %v", name, a.NeedsStepUp(), a.NeedsConfirm())
		}
		if name != "ou_create" && !strings.Contains(a.Script, "Get-ChangeableOu ([string]$p.dn)") {
			t.Errorf("%s changes an organizational unit without the refusals", name)
		}
	}
	for _, name := range []string{"ou_create", "ou_move"} {
		if !strings.Contains(scriptOf(t, name), "Assert-OuParent") {
			t.Errorf("%s does not check the parent", name)
		}
	}
	// The emptiness and subtree refusals come before anything is changed.
	del := scriptOf(t, "ou_delete")
	if i, j := strings.Index(del, "Stop-With 'not_empty'"), strings.Index(del, "Set-OuProtection $dn $false"); i < 0 || j < i {
		t.Error("ou_delete turns protection off before it knows the unit is empty")
	}
	if strings.Contains(del, "-Recursive @") || strings.Contains(del, "Confirm:$false -Recursive") {
		t.Error("ou_delete deletes what is inside")
	}
	if !strings.Contains(scriptOf(t, "ou_move"), "Test-UnderDn $target $dn") {
		t.Error("ou_move does not refuse its own subtree")
	}
}

func TestOrganizationalUnitNames(t *testing.T) {
	a, _ := catalog(t).Lookup("active_directory.ou_create")
	params := func(name string) json.RawMessage {
		return json.RawMessage(`{"parent":"DC=corp,DC=test","name":` + toJSON(name) + `}`)
	}
	for _, name := range []string{"Staff", "Sales and Marketing", "adw-ou-1", "B.V."} {
		if _, err := a.Validate(params(name)); err != nil {
			t.Errorf("%q: %v", name, err)
		}
	}
	for _, name := range []string{"", "Trailing ", "a,OU=b", "a=b", "x\\y", "O'Hara", "IT (London)", "a@b", "-x"} {
		if _, err := a.Validate(params(name)); err == nil {
			t.Errorf("%q was accepted", name)
		}
	}
}
