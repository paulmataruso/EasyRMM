package grouppolicy

import (
	"encoding/json"
	"strings"
	"testing"
)

func scriptText(t *testing.T, name string) string {
	t.Helper()
	a, ok := catalog(t).Lookup("group_policy." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a.Script
}

// Import-GPO takes from a backup only the files its Backup.xml lists and the extension list from there too, so a registry policy file
// the GPO did not have (the first firewall rule of a new GPO) was dropped by the import and the change was reported as not kept (found
// on a test domain, rc.19). A new Machine or User registry.pol is listed under the Registry extension, and the extension and its tool
// join the side's list, before the import.
func TestEditListsANewRegistryPolFileInTheBackup(t *testing.T) {
	s := scriptText(t, "backup_edit")
	for _, want := range []string{
		"function Add-RegistryPolToBackup",
		"{35378EAC-683F-11D2-A89A-00C04FBBCFA2}", "{D02B1F72-3407-48AE-BA88-E8213C6761F1}", "{D02B1F73-3407-48AE-BA88-E8213C6761F1}",
		"'MachineExtensionGuids'", "'UserExtensionGuids'", "%GPO_MACH_FSPATH%", "%GPO_USER_FSPATH%",
		"DomainSysvol\\GPO\\", "$fn_doc.Save($fn_backupXml)",
	} {
		if !strings.Contains(s, want) {
			t.Errorf("backup_edit lacks %s", want)
		}
	}
	call := strings.Index(s, "Add-RegistryPolToBackup $work")
	imp := strings.Index(s, "Import-GPO -BackupId")
	if call < 0 || imp < call {
		t.Fatalf("the backup is not changed before the import: %d %d", call, imp)
	}
	// Only a file the GPO did not have is listed; a file it had is already in the backup's list.
	if !strings.Contains(s[call-120:call], "$have -eq ''") {
		t.Error("an existing registry.pol is listed again")
	}
}

// gpo_get names where the GPO is linked in the same shape as the list does; it showed an empty list for a linked GPO because the row
// was never filled.
func TestGpoGetFillsTheLinks(t *testing.T) {
	s := scriptText(t, "gpo_get")
	if !strings.Contains(s, "$row['links'] = @(Get-GpoLinks ") {
		t.Error("gpo_get leaves links empty")
	}
	for _, want := range []string{"function Get-GpoLinks", "function ConvertTo-SomDn", "Get-TargetLinks @{ dn = $fn_dn"} {
		if !strings.Contains(s, want) {
			t.Errorf("gpo_get lacks %s", want)
		}
	}
}

// link_add and link_remove say where the GPO is linked after the change, so the next change needs no read first.
func TestLinkChangesSayWhereTheGpoIsLinkedNow(t *testing.T) {
	for _, name := range []string{"link_add", "link_remove"} {
		s := scriptText(t, name)
		if !strings.Contains(s, "@(Get-GpoLinkRows ([string]$p.id) $c)") || !strings.Contains(s, "$fn_data['linksSensitive']") {
			t.Errorf("%s does not report the links it left", name)
		}
	}
}

func TestChangedCarriesLinksSensitive(t *testing.T) {
	var ch Changed
	if err := json.Unmarshal([]byte(`{"summary":"x","linksSensitive":false}`), &ch); err != nil || ch.LinksSensitive == nil || *ch.LinksSensitive {
		t.Fatalf("linksSensitive false: %v %+v", err, ch)
	}
	ch = Changed{}
	if err := json.Unmarshal([]byte(`{"summary":"x"}`), &ch); err != nil || ch.LinksSensitive != nil {
		t.Fatalf("no linksSensitive: %v %+v", err, ch)
	}
}
