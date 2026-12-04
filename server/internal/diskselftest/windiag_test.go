package diskselftest

import (
	"regexp"
	"strings"
	"testing"
)

// No PowerShell is installed where this runs, so the Windows script is checked
// by what it says: its four actions and nothing else, a volume scan that only
// reads, a memory test that only sets the boot sequence once. It has run on no
// Windows computer (see docs/notes/feat-hardware-health.md).
func TestWindowsDiagnosticScriptIsReadOnlyAndSmall(t *testing.T) {
	for _, want := range []string{
		"'chkdsk' {", "'memtest' {", "'memtest_cancel' {", "'memtest_result' {", "default { Write-Output \"Unknown action: $action\"; exit 2 }",
		`'^[A-Za-z]:$'`, `chkdsk.exe" $drive /scan`, `/bootsequence '{memdiag}'`, `/deletevalue '{bootmgr}' bootsequence`,
	} {
		if !strings.Contains(winScript, want) {
			t.Errorf("the script lacks %q", want)
		}
	}
	code := regexp.MustCompile(`(?m)^\s*#.*$`).ReplaceAllString(winScript, "")
	// Nothing repairs a volume, restarts the computer, or changes the boot menu beyond the one-time sequence.
	for _, banned := range []string{"/f ", "/r ", "/x ", "/spotfix", "/offlinescanandfix", "/forceofflinefix", "/b ", "Restart-Computer", "shutdown", "/set", "/displayorder", "/default", "Remove-Item", "Set-Content", "Invoke-Expression", "iex "} {
		if strings.Contains(strings.ToLower(code), strings.ToLower(banned)) {
			t.Errorf("the script contains %q", banned)
		}
	}
	if n := strings.Count(code, "chkdsk.exe"); n != 1 {
		t.Errorf("%d chkdsk calls", n)
	}
	if n := strings.Count(code, "& $bcdedit"); n != 2 {
		t.Errorf("%d bcdedit calls", n)
	}
	if !strings.HasPrefix(winScript, "# EasyRMM Windows diagnostics") {
		t.Error("the script's header is gone")
	}
}
