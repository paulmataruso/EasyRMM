package winmod

import (
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
)

func TestCatalogChecksTheFrameworkFields(t *testing.T) {
	native := func(a *Action) { a.Script, a.ScriptSHA256, a.Native = "", "", "test.sample" }
	for name, mut := range map[string]func(*Action){
		"wait over the maximum":        func(a *Action) { a.Wait = MaxWait + time.Second },
		"negative wait":                func(a *Action) { a.Wait = -time.Second },
		"quick script action":          func(a *Action) { a.Quick = true },
		"quick native over 30 seconds": func(a *Action) { native(a); a.Quick, a.Timeout = true, QuickTimeout+1 },
		"invalidates without a change": func(a *Action) { a.Invalidates = []string{"defender.sample"} },
	} {
		a := sample()
		mut(&a)
		if _, err := NewCatalog(a); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	ok := sample()
	native(&ok)
	ok.Quick, ok.Timeout, ok.Wait = true, QuickTimeout, MaxWait
	if _, err := NewCatalog(ok); err != nil {
		t.Errorf("a quick native action: %v", err)
	}
}

func TestCatalogChecksInvalidatesNames(t *testing.T) {
	read, change := sample(), sample()
	change.Name, change.Changes = "defender.change", true
	other := sample()
	other.Module, other.Name = modules.DNS, "dns.sample"
	for name, target := range map[string]string{"unknown action": "defender.nope", "another module": "dns.sample"} {
		c := change
		c.Invalidates = []string{target}
		if _, err := NewCatalog(read, c, other); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	change.Invalidates = []string{"defender.sample"}
	if _, err := NewCatalog(read, change); err != nil {
		t.Errorf("a valid Invalidates: %v", err)
	}
}
