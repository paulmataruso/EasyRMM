package core

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// The catalog of ADR-0099 section 4, as data: tier, step-up, permission, timeout, freshness and schedule of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm                  rbac.Permission
		timeout               int
		fresh, sched          time.Duration
		confirm, stepUp, read bool
		subject               string
		deviceSubject         bool
	}
	const m = time.Minute
	want := map[string]row{
		"status":                {rbac.PermHyperVView, 60, 5 * m, time.Hour, false, false, true, "", false},
		"inventory":             {rbac.PermHyperVView, 180, 5 * m, time.Hour, false, false, true, "", false},
		"vm_list":               {rbac.PermHyperVView, 120, 30 * time.Second, 0, false, false, true, "", false},
		"vm_get":                {rbac.PermHyperVView, 60, m, 0, false, false, true, "", false},
		"tasks":                 {rbac.PermHyperVView, 30, m, 0, false, false, true, "", false},
		"host_browse":           {rbac.PermHyperVManage, 60, 0, 0, false, false, false, "", false},
		"tools_install":         {rbac.PermHyperVManage, 900, 0, 0, true, true, false, "device", true},
		"host_enhanced_session": {rbac.PermHyperVManage, 60, 0, 0, true, false, false, "device", true},
	}
	c := catalog(t)
	if len(c.Actions()) != len(want) {
		t.Errorf("%d actions, want %d", len(c.Actions()), len(want))
	}
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.Freshness != w.fresh || a.Schedule != w.sched ||
			a.NeedsConfirm() != w.confirm || a.NeedsStepUp() != w.stepUp || a.Subject != w.subject || a.SubjectIsDeviceName != w.deviceSubject {
			t.Errorf("%s: %+v", name, a)
		}
		if a.Changes != !w.read && name != "host_browse" || a.IsNative() || a.Sensitive {
			t.Errorf("%s: changes=%v native=%v sensitive=%v", name, a.Changes, a.IsNative(), a.Sensitive)
		}
	}
}

func TestPinsMatchScripts(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	c := catalog(t)
	if len(entries) != len(c.Actions()) || len(pins) != len(entries) {
		t.Errorf("%d scripts, %d actions, %d pins", len(entries), len(c.Actions()), len(pins))
	}
	for _, a := range c.Actions() {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", a.Name)
		}
		if strings.Contains(a.Script, "$env:") || strings.Contains(a.Script, "-ComputerName") || strings.Contains(a.Script, "-CimSession") {
			t.Errorf("%s reads the environment or reaches another computer", a.Name)
		}
	}
}

func TestSampleOutputs(t *testing.T) {
	a, _ := catalog(t).Lookup("hyperv.tasks")
	raw, err := os.ReadFile("testdata/sample/hyperv.tasks.txt")
	if err != nil {
		t.Fatal(err)
	}
	res, err := a.ParseResult(string(raw))
	if err != nil || !res.OK || res.Count != 2 {
		t.Fatalf("%v %+v", err, res)
	}
}

// A result with a field the schema lacks is refused, not stored.
func TestDecodersAreStrict(t *testing.T) {
	a, _ := catalog(t).Lookup("hyperv.tasks")
	if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"items":[],"extra":1},"error":null}`); err == nil {
		t.Error("an unknown field was accepted")
	}
}

func TestParameters(t *testing.T) {
	c := catalog(t)
	list, _ := c.Lookup("hyperv.vm_list")
	for _, bad := range []string{`{"state":"booting"}`, `{"pageSize":101}`, `{"after":"x"}`, `{"vmId":"x"}`} {
		if _, err := list.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("vm_list took %s", bad)
		}
	}
	// A hostile prefix is only ever compared with StartsWith, so it passes validation as text and is not interpreted.
	if _, err := list.Validate(json.RawMessage(`{"match":"a*[b]?\"$(x)","state":"off","pageSize":10}`)); err != nil {
		t.Error(err)
	}
	get, _ := c.Lookup("hyperv.vm_get")
	for _, bad := range []string{`{}`, `{"vmId":"*"}`, `{"vmId":"hv-guest-1"}`} {
		if _, err := get.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("vm_get took %s", bad)
		}
	}
	browse, _ := c.Lookup("hyperv.host_browse")
	for _, bad := range []string{`{"path":"C:\\a[1]"}`, `{"path":"relative"}`, `{"path":"C:\\a\\..\\b"}`, `{"path":"C:\\PROGRA~1"}`} {
		if _, err := browse.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("host_browse took %s", bad)
		}
	}
	for _, ok := range []string{`{}`, `{"path":"C:\\"}`, `{"path":"C:\\HyperV\\vm 1"}`} {
		if _, err := browse.Validate(json.RawMessage(ok)); err != nil {
			t.Errorf("host_browse refused %s: %v", ok, err)
		}
	}
	install, _ := c.Lookup("hyperv.tools_install")
	if _, err := install.Validate(json.RawMessage(`{}`)); err == nil {
		t.Error("tools_install without the computer's name")
	}
	if ck, err := install.Validate(json.RawMessage(`{"device":"EASYRMM-HV"}`)); err != nil || ck.Subject != "EASYRMM-HV" {
		t.Errorf("tools_install: %v", err)
	}
	enh, _ := c.Lookup("hyperv.host_enhanced_session")
	for _, bad := range []string{`{}`, `{"device":"EASYRMM-HV"}`, `{"device":"EASYRMM-HV","enabled":"yes"}`} {
		if _, err := enh.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("host_enhanced_session accepted %s", bad)
		}
	}
	if ck, err := enh.Validate(json.RawMessage(`{"device":"EASYRMM-HV","enabled":true}`)); err != nil || ck.Subject != "EASYRMM-HV" {
		t.Errorf("host_enhanced_session: %v", err)
	}
}
