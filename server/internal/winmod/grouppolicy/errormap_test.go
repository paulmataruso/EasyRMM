package grouppolicy

import (
	"strings"
	"testing"
)

// "Cannot find path ... because it does not exist" (a missing PolicyDefinitions folder) was read as "The domain has no such GPO or container."
// and the real message was thrown away. Only a Group Policy lookup is a missing GPO; a missing path is path_missing; every failure
// carries the real message. The mapping itself runs on Windows (errormap_windows_test.go); here the text of every script is held.
func TestErrorMappingIsInEveryScript(t *testing.T) {
	for _, name := range []string{"admx_manifest", "admx_fetch", "gpo_get", "backup_edit", "gpo_create"} {
		s := scriptText(t, name)
		if strings.Contains(s, "does not exist|No GPO|not found') { Stop-With 'not_found'") {
			t.Errorf("%s: a missing path is still read as a missing GPO", name)
		}
		for _, want := range []string{"function Stop-ForError", "'path_missing'", "function Get-Cause", "Substring(0, 300)", "ADIdentityNotFoundException"} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %s", name, want)
			}
		}
	}
}

// The ADMX reads look at their base folder first, and say which folder is missing.
func TestAdmxReadsCheckTheirBaseFirst(t *testing.T) {
	for _, name := range []string{"admx_manifest", "admx_fetch"} {
		s := scriptText(t, name)
		for _, want := range []string{"function Assert-TemplateBase", "'templates_missing'", "This controller has no PolicyDefinitions folder at "} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %s", name, want)
			}
		}
		i := strings.Index(s, "function Get-TemplateBase")
		j := strings.Index(s[i:], "function ConvertTo-GzipBase64")
		if n := strings.Count(s[i:i+j], "Assert-TemplateBase"); n != 2 {
			t.Errorf("%s: both ways out of Get-TemplateBase must check the folder, found %d checks", name, n)
		}
	}
}
