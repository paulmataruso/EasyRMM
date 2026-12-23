//go:build windows

package wintest

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
	"time"
)

// WaitDefender waits, at most five minutes, until Microsoft Defender's WMI
// provider answers. On a hosted runner it can be away for a while (the service
// is still starting, or restarting after a platform update), and every
// Mp cmdlet then fails with HRESULT 0x800106ba or "Provider load failure".
// Where it never answers, the test goes on and says so: what it does without
// Defender is the test's own business.
func WaitDefender(t *testing.T) {
	t.Helper()
	exe := filepath.Join(os.Getenv("SystemRoot"), `System32\WindowsPowerShell\v1.0\powershell.exe`)
	const script = "$ErrorActionPreference='Stop'; $null = Get-MpComputerStatus; $null = Get-MpPreference"
	for until := time.Now().Add(5 * time.Minute); ; time.Sleep(5 * time.Second) {
		out, err := exec.CommandContext(t.Context(), exe, "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", script).CombinedOutput() //nolint:gosec // a fixed script
		if err == nil {
			return
		}
		if time.Now().After(until) {
			t.Logf("Defender's WMI provider did not answer in five minutes: %v: %s", err, strings.TrimSpace(string(out)))
			return
		}
	}
}

// DefenderNotReady reports whether a cmdlet's output says Defender's provider
// was not there to ask.
func DefenderNotReady(out string) bool {
	return strings.Contains(out, "0x800106ba") || strings.Contains(out, "Provider load failure")
}
