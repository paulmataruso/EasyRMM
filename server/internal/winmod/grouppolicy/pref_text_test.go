package grouppolicy

import (
	"strings"
	"testing"
)

// Windows Server 2025's Set-GPPrefRegistryValue stores a text value one character short ("one" becomes "on") and reports success, and
// Get-GPPrefRegistryValue drops one more when it reads. pref_set must read the GPO's Registry.xml back and never report a value that
// was not written exactly.
func TestPrefSetVerifiesTheStoredText(t *testing.T) {
	a, ok := catalog(t).Lookup("group_policy.pref_set")
	if !ok {
		t.Fatal("no pref_set")
	}
	s := a.Script
	body := s[strings.Index(s, "Import-GroupPolicyModule\n    $c = Get-Context"):]
	write := strings.Index(body, "Set-GPPrefRegistryValue -Guid")
	check := strings.Index(body, "Test-PrefText (")
	redo := strings.LastIndex(body, "Set-GPPrefRegistryValue -Guid")
	refuse := strings.Index(body, "'value_not_stored'")
	done := strings.Index(body, "Write-Changed")
	if write < 0 || check < write || redo <= check || refuse <= redo || done <= refuse {
		t.Fatalf("the order is wrong: write %d check %d redo %d refuse %d done %d", write, check, redo, refuse, done)
	}
	for _, want := range []string{"'String', 'ExpandString'", "Remove-GPPrefRegistryValue", "Join-Text $want '#'", "Get-PrefStored"} {
		if !strings.Contains(body, want) {
			t.Errorf("pref_set lacks %s", want)
		}
	}
	// The value is read from the GPO's own file, so a text preference reads back exactly what the clients apply.
	if !strings.Contains(s, `'Preferences\Registry'`) || !strings.Contains(s, "'Registry.xml'") {
		t.Error("the stored text is not read from Registry.xml")
	}
	for _, banned := range []string{"Set-Content", "Out-File", "WriteAllText", "WriteAllBytes($file"} {
		if strings.Contains(s, banned) {
			t.Errorf("pref_set writes a file in SYSVOL (%s)", banned)
		}
	}
}

// Reading a text preference (the before and after of a change, and of a removal) comes from Registry.xml too.
func TestPrefReadsOfTextComeFromTheGposFile(t *testing.T) {
	for _, name := range []string{"pref_set", "pref_remove"} {
		a, _ := catalog(t).Lookup("group_policy." + name)
		i := strings.Index(a.Script, "function Get-RegEntry")
		j := strings.Index(a.Script[i:], "function Get-PrefStored")
		if i < 0 || j < 0 || !strings.Contains(a.Script[i:i+j], "Get-PrefStored") {
			t.Errorf("%s: Get-RegEntry does not read a text preference from Registry.xml", name)
		}
	}
}
