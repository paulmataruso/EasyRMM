package jobs

import (
	"strings"
	"testing"
)

// Undo removes the registry keys apply created once they are empty, and LSA
// protection is refused while a kernel debugger is enabled (ADR-0054).
func TestWindowsHardeningScriptKeysAndDebugger(t *testing.T) {
	for _, want := range []string{"function Get-ErMissingKeys", "function Remove-ErEmptyKeys", "Remove-ErEmptyKeys $Rec.created", "$r.created = @(Get-ErMissingKeys", "function Test-ErKernelDebugger", "Test-ErKernelDebugger)"} {
		if !strings.Contains(windowsHardeningScript, want) {
			t.Errorf("the script lacks %q", want)
		}
	}
}
