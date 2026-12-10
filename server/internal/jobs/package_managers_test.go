package jobs

import (
	"regexp"
	"strings"
	"testing"
)

// The ensure-package-managers script (ADR-0112): facts about its text that
// need no PowerShell. The Windows runner runs it for real
// (package_managers_windows_test.go).
func TestEnsureManagersScriptText(t *testing.T) {
	body := adminOnlyScript + ensureManagersScript
	if len(body) > MaxJobBody/4 {
		t.Fatalf("the script is %d bytes", len(body))
	}
	if strings.Count(ensureManagersScript, "# ---- the step ----") != 1 {
		t.Fatal("the marker between the functions and the step is missing or repeated")
	}
	// winget 1.30 refuses --accept-source-agreements on "source list" (read on the real
	// program): the check must not pass it, or it would fail on a computer where winget works.
	if m := regexp.MustCompile(`'source',\s*'list'[^)]*`).FindString(ensureManagersScript); m == "" || strings.Contains(m, "accept-source-agreements") {
		t.Fatalf("the source list check: %q", m)
	}
	for _, want := range []string{
		"Repair-WinGetPackageManager -AllUsers", "Microsoft.WinGet.Client", // Microsoft's documented way for SYSTEM and Server 2019/2022
		"https://community.chocolatey.org/install.ps1", "Test-AdminOnly",
		"package-managers.json",
	} {
		if !strings.Contains(adminOnlyScript+ensureManagersScript, want) {
			t.Errorf("the script does not contain %q", want)
		}
	}
	// Nothing in the script takes an argument or a value from outside: every address is fixed.
	if strings.Contains(ensureManagersScript, "$args") {
		t.Error("the script reads arguments")
	}
	for _, u := range regexp.MustCompile(`https?://[^\s'"]+`).FindAllString(ensureManagersScript, -1) {
		if !strings.HasPrefix(u, "https://community.chocolatey.org/") {
			t.Errorf("the script names an address: %s", u)
		}
	}
}
