package transfer

import (
	"strings"
	"testing"
)

// createFolder is asked for by name: every action that writes into a typed folder takes it, a missing folder is refused with its own
// code without it, and the folder is made by the operation's first step (written down), never by the script that only starts it.
func TestCreateFolder(t *testing.T) {
	for _, name := range []string{"vm_export", "checkpoint_export", "vm_export_share", "vm_import"} {
		s := body(t, name)
		for _, want := range []string{"Get-Prop $p 'createFolder'", "'folder_missing'", "createFolder = $make"} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %s", name, want)
			}
		}
		if strings.Contains(s, "New-RequestedFolder") || strings.Contains(s, "CreateDirectory") {
			t.Errorf("%s makes a folder before the operation is recorded", name)
		}
	}
	st := steps(t)
	for _, c := range [][2]string{
		{"function Invoke-Step-write-job", "function Start-TxExport"},
		{"function Invoke-TxShareExport", "function Invoke-Step-write-manifest"},
		{"function Invoke-Step-import_copy-copy", "function Invoke-Step-import_copy-complete"},
	} {
		if !strings.Contains(between(t, st, c[0], c[1]), "New-RequestedFolder") {
			t.Errorf("%s does not make the requested folder", c[0])
		}
	}
}

// The copy makes the folder before it looks for it: the other way round, a destination that was to be made is refused as gone.
func TestImportMakesItsDestinationFirst(t *testing.T) {
	copyStep := between(t, steps(t), "function Invoke-Step-import_copy-copy", "function Invoke-Step-import_copy-complete")
	made, looked := strings.Index(copyStep, "New-RequestedFolder"), strings.Index(copyStep, "The destination folder is not there any more.")
	if made < 0 || looked < 0 || made > looked {
		t.Error("import_copy looks for its destination before it makes it")
	}
}

// Under a new ID the copy's last step removes what it copied under the exported machine's ID; an import that keeps the ID has no such step.
func TestImportNewIDTidies(t *testing.T) {
	imp := body(t, "vm_import")
	if !strings.Contains(imp, "if ($idMode -eq 'newId') { $steps += [pscustomobject]@{ name = 'tidy'") {
		t.Error("vm_import does not add the tidy step for a new ID")
	}
	if !strings.Contains(between(t, steps(t), "function Invoke-Step-import_copy-tidy", "function Test-Step-import_copy-tidy"), "Remove-ImportStrays") {
		t.Error("the tidy step removes nothing")
	}
}
