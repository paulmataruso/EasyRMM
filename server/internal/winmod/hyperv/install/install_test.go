package install

import (
	"encoding/json"
	"reflect"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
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

func action(t *testing.T, name string) winmod.Action {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a
}

// The five actions are the contract's Windows ones, with the plan's permissions and tiers.
func TestCatalogue(t *testing.T) {
	want := map[string]struct {
		perm        rbac.Permission
		destructive bool
		operation   bool
	}{
		hvaccess.ActionVMAgentProbe:          {rbac.PermHyperVManage, false, false},
		hvaccess.ActionVMAgentPreflight:      {rbac.PermHyperVManage, false, false},
		hvaccess.ActionVMAgentInstallStart:   {rbac.PermHyperVManage, true, true},
		hvaccess.ActionVMAgentInstallStatus:  {rbac.PermHyperVView, false, false},
		hvaccess.ActionVMAgentInstallCleanup: {rbac.PermHyperVManage, true, false},
	}
	c := catalog(t)
	if len(c.Actions()) != len(want) {
		t.Fatalf("%d actions", len(c.Actions()))
	}
	for name, w := range want {
		a := action(t, name)
		if a.Permission != w.perm || a.Destructive != w.destructive || (a.Operation == OperationKind) != w.operation || a.IsNative() {
			t.Errorf("%s: %+v", name, a)
		}
		if w.destructive && (!a.NeedsStepUp() || !a.NeedsConfirm() || a.Subject != "vmName") {
			t.Errorf("%s needs a step-up and the VM's name typed", name)
		}
		if a.Sensitive {
			t.Errorf("%s: a result with no secret is not sensitive", name)
		}
	}
	if !action(t, hvaccess.ActionVMAgentInstallStart).NoHold {
		t.Error("an install changes the guest only: it holds no restart")
	}
	for _, n := range hvaccess.NativeActions {
		if n == hvaccess.ActionVMAgentInstallSSHStart {
			if _, ok := c.Lookup("hyperv." + n); ok {
				t.Error("the Linux install is WP-A7's native action, not this package's")
			}
		}
	}
}

// A password, a key and the token are Secret parameters: sealed apart, never audited. Nothing else is.
func TestSecretsAreSecret(t *testing.T) {
	secrets := map[string]bool{"guestPassword": true, "token": true}
	for _, a := range catalog(t).Actions() {
		for _, p := range a.Params {
			if p.Secret != secrets[p.Name] {
				t.Errorf("%s.%s: Secret = %v", a.Name, p.Name, p.Secret)
			}
			if secrets[p.Name] && p.Type != winmod.Text {
				t.Errorf("%s.%s is not text", a.Name, p.Name)
			}
		}
	}
	// A hostile value is refused or kept out of the audit: the validated audit copy holds no secret.
	a := action(t, hvaccess.ActionVMAgentInstallStart)
	in := map[string]any{
		"vmId": "aabbccdd-0000-0000-0000-000000000001", "vmName": "vm", "installId": "aabbccdd-1111-2222-3333-444455556666",
		"serverUrl": "https://rmm.example.test", "keyPin": strings.Repeat("a", 64), "guestUser": ".\\hvtest",
		"guestPassword": "SECRET-PASSWORD-VALUE", "token": "ert_SECRET-TOKEN-VALUE-0123", "opId": "11111111-2222-3333-4444-555555555555",
	}
	raw, _ := json.Marshal(in)
	chk, err := a.Validate(raw)
	if err != nil {
		t.Fatal(err)
	}
	audit, _ := json.Marshal(chk.Audit)
	if strings.Contains(string(audit), "SECRET") {
		t.Fatalf("a secret is in the audit copy: %s", audit)
	}
	if len(chk.Secrets) != 2 {
		t.Fatalf("secrets: %v", chk.Secrets)
	}
	if strings.Contains(string(chk.Params), "SECRET") {
		t.Fatalf("a secret is in the stored parameters: %s", chk.Params)
	}
}

// What the server sends is checked before a job exists: the address is https only, the pin is hex, the install ID is a GUID.
func TestParametersAreChecked(t *testing.T) {
	a := action(t, hvaccess.ActionVMAgentInstallStart)
	ok := map[string]any{
		"vmId": "aabbccdd-0000-0000-0000-000000000001", "vmName": "vm", "installId": "aabbccdd-1111-2222-3333-444455556666",
		"serverUrl": "https://rmm.example.test:8443", "keyPin": strings.Repeat("A", 64), "guestUser": "u", "guestPassword": "p",
		"token": "ert_0123456789abcdef", "opId": "11111111-2222-3333-4444-555555555555",
	}
	try := func(k string, v any) error {
		in := map[string]any{}
		for kk, vv := range ok {
			in[kk] = vv
		}
		if v == nil {
			delete(in, k)
		} else {
			in[k] = v
		}
		raw, _ := json.Marshal(in)
		_, err := a.Validate(raw)
		return err
	}
	if err := try("vmName", "vm"); err != nil {
		t.Fatalf("a good request: %v", err)
	}
	for k, v := range map[string]any{
		"serverUrl": "http://rmm.example.test", "installId": "not-a-guid", "keyPin": "xyz", "opId": nil, "token": nil, "guestPassword": nil,
	} {
		if try(k, v) == nil {
			t.Errorf("%s = %v was accepted", k, v)
		}
	}
	for _, bad := range []string{"https://x/a b", "https://x/$(id)", "https://x'; Remove-Item", "https://x\"", "https://x/path"} {
		if try("serverUrl", bad) == nil {
			t.Errorf("serverUrl %q was accepted", bad)
		}
	}
}

func TestPinsMatchScripts(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 5 || len(pins) != 5 {
		t.Fatalf("%d scripts, %d pins", len(entries), len(pins))
	}
	for _, a := range catalog(t).Actions() {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", a.Name)
		}
	}
}

// The typed results are the contract's, plus the fields only this package's scripts add; no contract field is missing.
func TestResultsHoldTheContract(t *testing.T) {
	pairs := map[string][2]any{
		"probe":     {hvaccess.VMAgentProbeResult{}, ProbeResult{}},
		"preflight": {hvaccess.VMAgentPreflightResult{}, PreflightResult{}},
		"status":    {hvaccess.VMAgentInstallStatusResult{}, StatusResult{}},
		"cleanup":   {hvaccess.VMAgentInstallCleanupResult{}, CleanupResult{}},
	}
	for name, p := range pairs {
		have := map[string]bool{}
		rt := reflect.TypeOf(p[1])
		for i := 0; i < rt.NumField(); i++ {
			have[strings.Split(rt.Field(i).Tag.Get("json"), ",")[0]] = true
		}
		ct := reflect.TypeOf(p[0])
		for i := 0; i < ct.NumField(); i++ {
			if tag := strings.Split(ct.Field(i).Tag.Get("json"), ",")[0]; !have[tag] {
				t.Errorf("%s: the contract's %q is missing", name, tag)
			}
		}
	}
	start := map[string]bool{}
	rt := reflect.TypeOf(StartResult{})
	for i := 0; i < rt.NumField(); i++ {
		start[strings.Split(rt.Field(i).Tag.Get("json"), ",")[0]] = true
	}
	for _, k := range []string{"opId", "installId", "state", "revision", "epoch", "alreadyStarted"} {
		if !start[k] {
			t.Errorf("a start result lacks %q (contract section 7.1)", k)
		}
	}
}

// What a guest wrote cannot become a result the server trusts: the typed decode refuses a field the type does not have.
func TestResultsRefuseStrangers(t *testing.T) {
	a := action(t, hvaccess.ActionVMAgentInstallStatus)
	if _, err := a.Decode(json.RawMessage(`{"known":true,"step":"start","vmState":"running"}`)); err != nil {
		t.Fatal(err)
	}
	if _, err := a.Decode(json.RawMessage(`{"known":true,"vmState":"running","password":"x"}`)); err == nil {
		t.Fatal("an unknown field was accepted")
	}
}
