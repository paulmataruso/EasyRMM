package grouppolicy

import (
	"strings"
	"testing"
)

const regKey = `HKLM\Software\Policies\Contoso\App`

func regParams(extra string) string {
	return `{"id":"` + gpoID + `","scope":"computer","key":"` + strings.ReplaceAll(regKey, `\`, `\\`) + `","valueName":"Mode",` +
		`"reason":"Set the app mode for the pilot"` + extra + `}`
}

func TestRegistryValidation(t *testing.T) {
	for action, params := range map[string]string{
		"reg_list":    `{"id":"` + gpoID + `","scope":"user","key":"HKCU\\Software\\Policies\\Contoso"}`,
		"reg_set":     regParams(`,"type":"DWord","value":"4294967295"`),
		"reg_set_qw":  regParams(`,"type":"QWord","value":"18446744073709551615"`),
		"reg_set_bin": regParams(`,"type":"Binary","value":"0a1B"`),
		"reg_set_ml":  regParams(`,"type":"MultiString","value":"a|b c|d"`),
		"reg_set_ml0": regParams(`,"type":"MultiString","value":""`),
		"reg_set_str": regParams(`,"type":"String","value":"C:\\Program Files\\App;x"`),
		"reg_set_off": regParams(`,"disable":true`),
		"reg_remove":  regParams(``),
		"pref_set":    regParams(`,"type":"String","value":"x","action":"Update"`),
		"pref_delete": regParams(`,"action":"Delete"`),
		"pref_remove": regParams(``),
	} {
		name := action
		switch {
		case strings.HasPrefix(action, "reg_set"):
			name = "reg_set"
		case strings.HasPrefix(action, "pref_delete"):
			name = "pref_set"
		}
		if err := validate(t, name, params); err != nil {
			t.Errorf("%s: %v", action, err)
		}
	}
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"DWord","value":"4294967296"`)), "params.value", "DWord")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"DWord","value":"-1"`)), "params.value", "DWord")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"DWord","value":"1 ; calc"`)), "params.value", "DWord")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"QWord","value":"x"`)), "params.value", "QWord")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"Binary","value":"0A1"`)), "params.value", "hexadecimal")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"Binary","value":"ZZ"`)), "params.value", "hexadecimal")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"MultiString","value":"a||b"`)), "params.value", "empty item")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"Nope","value":"1"`)), "params.type", "one of")
	fieldHas(t, validate(t, "reg_set", regParams(`,"value":"1"`)), "params.type", "type")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"String"`)), "params.value", "value")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"String","value":"x","disable":true`)), "params.type", "no value")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"String","value":"a\u0000b"`)), "params.value", "character")
	fieldHas(t, validate(t, "reg_set", regParams(`,"type":"String","value":"`+strings.Repeat("x", 2001)+`"`)), "params.value", "long")
	fieldHas(t, validate(t, "pref_set", regParams(`,"type":"String","value":"x","action":"Nope"`)), "params.action", "one of")
}

func TestRegistryKeyAndNameAreChecked(t *testing.T) {
	why := `"reason":"Set the app mode for the pilot"`
	mk := func(scope, key, name string) string {
		return `{"id":"` + gpoID + `","scope":"` + scope + `","key":"` + key + `","valueName":"` + name + `",` + why + `,"type":"String","value":"x"}`
	}
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKCU\\Software\\X`, "N")), "params.key", "HKLM")
	fieldHas(t, validate(t, "reg_set", mk("user", `HKLM\\Software\\X`, "N")), "params.key", "HKLM")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKEY_LOCAL_MACHINE\\Software\\X`, "N")), "params.key", "form")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKLM\\Software\\X\\`, "N")), "params.key", "form")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKLM\\\\Software`, "N")), "params.key", "form")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKLM\\Soft\"ware`, "N")), "params.key", "form")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKLM`+strings.Repeat(`\\a`, 17), "N")), "params.key", "16 levels")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKLM\\`+strings.Repeat("a", 256), "N")), "params.key", "255")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKLM\\Software\\X`, `a\\b`)), "params.valueName", "form")
	fieldHas(t, validate(t, "reg_set", mk("computer", `HKLM\\Software\\X`, `a|b`)), "params.valueName", "form")
	fieldHas(t, validate(t, "reg_set", mk("elsewhere", `HKLM\\Software\\X`, "N")), "params.scope", "one of")
	// A name with spaces is a policy like any other; the hive is upper case, as the cmdlets and the report write it.
	if err := validate(t, "reg_set", mk("computer", `HKLM\\Software\\My App`, "Do not run")); err != nil {
		t.Errorf("a key with a space: %v", err)
	}
	fieldHas(t, validate(t, "reg_set", mk("computer", `hklm\\Software\\X`, "N")), "params.key", "form")
}

// A change to a Default policy needs its name typed in full, like every other change (ADR-0083 section 7), and goes to a
// second person.
func TestRegistryChangesOfDefaultPolicies(t *testing.T) {
	for _, id := range []string{DefaultDomainPolicyID, DefaultControllersPolicyID} {
		name := DefaultPolicies[id]
		base := `{"id":"` + id + `","scope":"computer","key":"HKLM\\Software\\X","valueName":"N","reason":"Tighten the baseline"`
		for action, tail := range map[string]string{
			"reg_set":     `,"type":"String","value":"x"`,
			"reg_remove":  ``,
			"pref_set":    `,"type":"String","value":"x","action":"Create"`,
			"pref_remove": ``,
		} {
			fieldHas(t, validate(t, action, base+tail+`}`), "params.confirmName", "in full")
			if err := validate(t, action, base+tail+`,"confirmName":"`+name+`"}`); err != nil {
				t.Errorf("%s with the name typed: %v", action, err)
			}
		}
	}
	for _, a := range []string{"group_policy.reg_set", "group_policy.reg_remove", "group_policy.pref_set", "group_policy.pref_remove"} {
		if !NeedsApprovalCheck(a) {
			t.Errorf("%s: the approval gate must look at it", a)
		}
		if got := Sensitivity(a, map[string]any{"id": DefaultDomainPolicyID}); got != "default_policy" {
			t.Errorf("%s on a Default policy: %q", a, got)
		}
	}
	if NeedsApprovalCheck("group_policy.reg_list") {
		t.Error("a read is not gated")
	}
}

func TestRegistrySampleOutputs(t *testing.T) {
	c := catalog(t)
	list, _ := c.Lookup("group_policy.reg_list")
	res, err := list.ParseResult(`EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"scope":"computer","key":"HKLM\\Software\\Policies\\Contoso","truncated":false,"entries":[` +
		`{"key":"HKLM\\Software\\Policies\\Contoso","name":"Mode","type":"DWord","value":"1","state":"Set"},` +
		`{"key":"HKLM\\Software\\Policies\\Contoso","name":"Paths","type":"MultiString","value":"a|b","state":"Set"},` +
		`{"key":"HKLM\\Software\\Policies\\Contoso","name":"Blob","type":"Binary","value":"0A1B","state":"Set"}]},"error":null}`)
	if err != nil || !res.OK {
		t.Fatal(err)
	}
	if _, err := list.ParseResult(`EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"scope":"computer","key":"HKLM\\X","truncated":false,"entries":[],"extra":1},"error":null}`); err == nil {
		t.Error("a field the schema does not know was accepted")
	}
	for _, name := range []string{"reg_set", "reg_remove", "pref_set", "pref_remove"} {
		a, _ := c.Lookup("group_policy." + name)
		line := `EASYRMM-WINMOD-RESULT-V1 {"ok":true,"version":1,"data":{"summary":"Set a policy","before":{"HKLM\\Software\\X\\N":"not configured"},"after":{"HKLM\\Software\\X\\N":"DWord: 1"},` +
			`"gpoId":"` + gpoID + `","gpoName":"A","backup":null,"versionBefore":{"computer":{"directory":1,"sysvol":1},"user":{"directory":0,"sysvol":0}},` +
			`"versionAfter":{"computer":{"directory":2,"sysvol":2},"user":{"directory":0,"sysvol":0}}},"error":null}`
		if r, err := a.ParseResult(line); err != nil || !r.OK {
			t.Errorf("%s: %v", name, err)
		}
	}
}

func TestRegistryScriptsCallOnlyTheCmdlets(t *testing.T) {
	want := map[string]string{
		"reg_set": "Set-GPRegistryValue", "reg_remove": "Remove-GPRegistryValue", "reg_list": "Get-GPRegistryValue",
		"pref_set": "Set-GPPrefRegistryValue", "pref_remove": "Remove-GPPrefRegistryValue",
	}
	for name, cmdlet := range want {
		a, _ := catalog(t).Lookup("group_policy." + name)
		if !strings.Contains(a.Script, cmdlet+" ") {
			t.Errorf("%s: does not call %s", name, cmdlet)
		}
		for _, banned := range []string{"Registry.pol", "New-Item -Path HKLM", "reg.exe", "Import-GPO", "Out-File", "Set-Content"} {
			if strings.Contains(a.Script, banned) {
				t.Errorf("%s: holds %q", name, banned)
			}
		}
	}
}
