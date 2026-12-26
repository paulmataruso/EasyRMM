package domainmember

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/adaccount"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func TestCatalog(t *testing.T) {
	c := catalog(t)
	for _, a := range c.Actions() {
		if agentproto.HashScript(a.Script) != pins[strings.TrimPrefix(a.Name, "domain_member.")] {
			t.Errorf("%s does not match its pin", a.Name)
		}
		if !strings.Contains(a.Script, "DomainRole -ge 4") {
			t.Errorf("%s does not refuse a domain controller", a.Name)
		}
	}
	if !modules.IsNonRole(modules.DomainMember) || !modules.Known(modules.DomainMember) {
		t.Error("domain_member runs on any Windows computer")
	}
	repair, _ := c.Lookup(adaccount.ActionTrustRepair)
	if !repair.NeedsStepUp() || !repair.NeedsConfirm() || !repair.Changes {
		t.Error("the repair needs a step-up and the computer's name")
	}
	// The account comes from the server alone.
	for _, doc := range []string{`{"computer":"PC1","credUser":"CORP\\a"}`, `{"computer":"PC1","credPassword":"x"}`, `{}`} {
		if _, err := repair.Validate(json.RawMessage(doc)); err == nil {
			t.Errorf("%s was accepted", doc)
		}
	}
}

// The repair takes the organization's Active Directory account, and without one it is refused.
func TestRepairIsGivenTheAccount(t *testing.T) {
	src := &adaccount.Source{}
	for _, a := range src.Wrap(Actions()) {
		if (a.Prepare != nil) != (a.Name == adaccount.ActionTrustRepair) {
			t.Errorf("%s: prepare is %v", a.Name, a.Prepare != nil)
		}
	}
}

func TestResultsDecode(t *testing.T) {
	c := catalog(t)
	for name, doc := range map[string]string{
		"domain_member.trust_test":  `{"domain":"corp.test","ok":true}`,
		adaccount.ActionTrustRepair: `{"domain":"corp.test","wasOk":false,"ok":true}`,
	} {
		a, _ := c.Lookup(name)
		if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + doc + `,"error":null}`); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
}
