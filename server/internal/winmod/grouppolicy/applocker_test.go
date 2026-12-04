package grouppolicy

import (
	"strings"
	"testing"
)

func TestAppLockerChangesRunThroughTheGates(t *testing.T) {
	c := catalog(t)
	for _, a := range appLockerActions() {
		short := strings.TrimPrefix(a.Name, "group_policy.")
		if _, ok := c.Lookup(a.Name); !ok {
			t.Errorf("%s is not in the catalogue", a.Name)
		}
		if !a.Changes {
			continue
		}
		if !modifies[short] || !contentChange[short] {
			t.Errorf("%s changes a GPO but is not in the lists the gates read", short)
		}
		if !a.NeedsStepUp() {
			t.Errorf("%s needs no step-up", short)
		}
		if !strings.Contains(a.Script, "Assert-PolicyUnchanged") || !strings.Contains(a.Script, "Save-GpoBackup") {
			t.Errorf("%s makes no backup or check that the policy is the one that was read", short)
		}
	}
}

func TestAppLockerParameters(t *testing.T) {
	why := `"reason":"Allow the line of business program"`
	base := `"baseSha256":"` + strings.Repeat("a", 64) + `"`
	head := `"id":"` + gpoID + `","collection":"Exe",` + base + `,"name":"Allow LOB","sid":"S-1-1-0","action":"Allow",` + why
	for name, ok := range map[string]string{
		"path":      `{` + head + `,"kind":"path","path":"%PROGRAMFILES%\\Contoso\\*"}`,
		"publisher": `{` + head + `,"kind":"publisher","publisherName":"O=CONTOSO, L=REDMOND, S=WA, C=US","productName":"*","binaryName":"*","lowVersion":"*","highVersion":"*"}`,
		"hash":      `{` + head + `,"kind":"hash","hashData":"0x` + strings.Repeat("AB", 32) + `","sourceFileName":"tool.exe","sourceFileLength":1234}`,
		"existing":  `{` + head + `,"ruleId":"` + gpoID + `","kind":"path","path":"C:\\Tools\\x.exe"}`,
	} {
		if err := validate(t, "applocker_rule_set", ok); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	for name, bad := range map[string]string{
		"a path with a quote":        `{` + head + `,"kind":"path","path":"C:\\x\"y"}`,
		"a path with a line break":   `{` + head + `,"kind":"path","path":"C:\\x\ny"}`,
		"a path kind with no path":   `{` + head + `,"kind":"path"}`,
		"a publisher with no fields": `{` + head + `,"kind":"publisher","publisherName":"O=X"}`,
		"a path in a hash rule":      `{` + head + `,"kind":"hash","path":"C:\\x","hashData":"0x` + strings.Repeat("AB", 32) + `","sourceFileName":"a.exe","sourceFileLength":1}`,
		"a short hash":               `{` + head + `,"kind":"hash","hashData":"0xABCD","sourceFileName":"a.exe","sourceFileLength":1}`,
		"a file name with a path":    `{` + head + `,"kind":"hash","hashData":"0x` + strings.Repeat("AB", 32) + `","sourceFileName":"C:\\a.exe","sourceFileLength":1}`,
		"a version that is not one":  `{` + head + `,"kind":"publisher","publisherName":"O=X","productName":"*","binaryName":"*","lowVersion":"1.x","highVersion":"*"}`,
		"a collection that is none":  `{"id":"` + gpoID + `","collection":"Bat",` + base + `,"name":"x","sid":"S-1-1-0","action":"Allow","kind":"path","path":"a",` + why + `}`,
		"an action that is none":     `{"id":"` + gpoID + `","collection":"Exe",` + base + `,"name":"x","sid":"S-1-1-0","action":"Permit","kind":"path","path":"a",` + why + `}`,
		"no base hash":               `{"id":"` + gpoID + `","collection":"Exe","name":"x","sid":"S-1-1-0","action":"Allow","kind":"path","path":"a",` + why + `}`,
		"a trustee that is no SID":   `{"id":"` + gpoID + `","collection":"Exe",` + base + `,"name":"x","sid":"Everyone","action":"Allow","kind":"path","path":"a",` + why + `}`,
	} {
		if err := validate(t, "applocker_rule_set", bad); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if err := validate(t, "applocker_mode_set", `{"id":"`+gpoID+`","collection":"Exe",`+base+`,"mode":"Enabled",`+why+`}`); err != nil {
		t.Errorf("a mode change: %v", err)
	}
	if err := validate(t, "applocker_mode_set", `{"id":"`+gpoID+`","collection":"Exe",`+base+`,"mode":"Block",`+why+`}`); err == nil {
		t.Error("a mode that is none")
	}
}

// The scripts that could lock a whole fleet out keep their refusals.
func TestAppLockerScriptsRefuseWhatWouldBlockEverything(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"applocker_mode_set", "applocker_rule_remove"} {
		a, _ := c.Lookup("group_policy." + name)
		if !strings.Contains(a.Script, "would_block_all") || !strings.Contains(a.Script, "S-1-5-32-544") {
			t.Errorf("%s lost its check for an Allow rule for Administrators", name)
		}
	}
	a, _ := c.Lookup("group_policy.applocker_rule_set")
	if strings.Contains(a.Script, "Invoke-Expression") || !strings.Contains(a.Script, "SetAttribute") {
		t.Error("a rule is not built with the XML object model")
	}
	l, _ := c.Lookup("group_policy.applocker_list")
	if l.Changes || l.Permission == a.Permission {
		t.Errorf("the list is a plain read: %+v", l)
	}
}

// A manifest leaves out "delete" when it is false; under strict mode a script that reads the property fails on every edit (found on a test
// domain). Every read of a manifest's optional property goes through Get-Prop.
func TestEditScriptReadsOptionalManifestPropertiesSafely(t *testing.T) {
	a, _ := catalog(t).Lookup("group_policy.backup_edit")
	if strings.Contains(a.Script, "$f.delete") || !strings.Contains(a.Script, "Get-Prop $f 'delete'") {
		t.Error("backup_edit reads the manifest's delete property directly")
	}
}
