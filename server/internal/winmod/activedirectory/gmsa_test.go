package activedirectory

import (
	"encoding/json"
	"strings"
	"testing"
)

const gmsaDomain = "S-1-5-21-1004336348-1177238915-682003330"

func TestGmsaParameters(t *testing.T) {
	create, _ := catalog(t).Lookup("active_directory.gmsa_create")
	good := `{"name":"web-svc","allowed":"` + gmsaDomain + `-1113,` + gmsaDomain + `-1300","spns":"HTTP/web.corp.test,MSSQLSvc/db.corp.test:1433"}`
	if _, err := create.Validate(json.RawMessage(good)); err != nil {
		t.Fatal(err)
	}
	for name, bad := range map[string]string{
		"no one allowed":        `{"name":"web"}`,
		"a name too long":       `{"name":"abcdefghijklmnop","allowed":"` + gmsaDomain + `-1113"}`,
		"a name with a $":       `{"name":"web$","allowed":"` + gmsaDomain + `-1113"}`,
		"a name ending in .":    `{"name":"web.","allowed":"` + gmsaDomain + `-1113"}`,
		"a built-in group":      `{"name":"web","allowed":"S-1-5-32-544"}`,
		"a name, not a SID":     `{"name":"web","allowed":"PC1$"}`,
		"a filter in an SPN":    `{"name":"web","allowed":"` + gmsaDomain + `-1113","spns":"HTTP/*)(x=y"}`,
		"a short host name":     `{"name":"web","allowed":"` + gmsaDomain + `-1113","dnsName":"web"}`,
		"an interval too long":  `{"name":"web","allowed":"` + gmsaDomain + `-1113","intervalDays":400}`,
		"a password parameter?": `{"name":"web","allowed":"` + gmsaDomain + `-1113","password":"x"}`,
	} {
		if _, err := create.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted: %s", name, bad)
		}
	}
}

func TestGmsaChanges(t *testing.T) {
	c := catalog(t)
	update, _ := c.Lookup("active_directory.gmsa_update")
	if _, err := update.Validate(json.RawMessage(`{"id":"` + gmsaDomain + `-1200"}`)); err == nil {
		t.Error("a change of nothing was accepted")
	}
	if _, err := update.Validate(json.RawMessage(`{"id":"` + gmsaDomain + `-1200","spns":""}`)); err != nil {
		t.Errorf("clearing the service principal names: %v", err)
	}
	for _, name := range []string{"gmsa_update", "gmsa_delete", "gmsa_kds_create"} {
		if a, _ := c.Lookup("active_directory." + name); !a.NeedsStepUp() {
			t.Errorf("%s needs a step-up", name)
		}
	}
}

// The password of a service account is never asked of the directory: not by name and not with every property. A
// change or a delete goes through the guard first.
func TestGmsaScriptsNeverReadThePassword(t *testing.T) {
	for _, name := range []string{"gmsa_list", "gmsa_create", "gmsa_update", "gmsa_delete", "gmsa_kds_create"} {
		for _, line := range strings.Split(scriptOf(t, name), "\n") {
			code := strings.TrimSpace(line)
			if strings.HasPrefix(code, "#") {
				continue
			}
			if strings.Contains(code, "msDS-ManagedPassword") && !strings.Contains(code, "msDS-ManagedPasswordInterval") {
				t.Errorf("%s asks for the password: %s", name, code)
			}
			if strings.Contains(code, "-Properties '*'") || strings.Contains(code, "-Properties *") {
				t.Errorf("%s reads every property: %s", name, code)
			}
		}
	}
	for _, name := range []string{"gmsa_update", "gmsa_delete"} {
		if !strings.Contains(scriptOf(t, name), "$o = Get-ChangeableGmsa ([string]$p.id) $c") {
			t.Errorf("%s does not go through the guard", name)
		}
	}
}
