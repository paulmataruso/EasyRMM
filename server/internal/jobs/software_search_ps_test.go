package jobs

import (
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"testing"
)

// The parser tests carry "OnWindows" so that the Windows runner runs them in Windows PowerShell 5.1 too.

// powershell finds a PowerShell to run the parsers in: PowerShell 7 where it
// is installed, else Windows PowerShell 5.1 (what the agent runs the script
// in on a Windows computer).
func powershell(t *testing.T) string {
	t.Helper()
	if p, err := exec.LookPath("powershell.exe"); err == nil {
		return p
	}
	if p, err := exec.LookPath("pwsh"); err == nil {
		return p
	}
	t.Skip("no PowerShell is installed")
	return ""
}

// runPSParser runs a call of the parsers of search.ps1 on a fixture, whose
// text is in $text, and returns what it prints.
func runPSParser(t *testing.T, call, fixtureName string) string {
	t.Helper()
	ps := powershell(t)
	dir := t.TempDir()
	body := searchParsers(t, searchWindowsScript) +
		"\n$text = [IO.File]::ReadAllText($env:FIXTURE, [Text.Encoding]::UTF8)\n$lines = $text -split \"`r?`n\"\n" + call + "\n"
	script := filepath.Join(dir, "p.ps1")
	if err := os.WriteFile(script, []byte(body), 0o600); err != nil {
		t.Fatal(err)
	}
	cmd := exec.Command(ps, "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "Bypass", "-File", script)
	cmd.Env = append(os.Environ(), "FIXTURE="+filepath.Join("testdata", "search", fixtureName))
	out, err := cmd.CombinedOutput()
	if err != nil {
		t.Fatalf("%s: %v\n%s", call, err, out)
	}
	return strings.TrimSpace(string(out))
}

// Real output of choco search --limit-output (Chocolatey 2.7.5, a GitHub
// Windows runner, 2026-12-07).
func TestSearchParserChocoOnWindows(t *testing.T) {
	got := parsedOK(t, SearchChoco, runPSParser(t, "ConvertTo-SearchJson (ConvertFrom-ChocoSearch $lines)", "choco-7zip.txt"))
	if len(got) != 25 || got[0].ID != "7zip" || got[0].Version != "26.6.0" || got[1].ID != "7zip.commandline" || got[1].Version != "16.2.0.20170209" || got[0].Source != "choco" {
		t.Fatalf("%d items, %+v", len(got), got[:2])
	}
	if out := runPSParser(t, "ConvertTo-SearchJson (ConvertFrom-ChocoSearch $lines)", "choco-none.txt"); out != "[]" {
		t.Fatalf("no results: %q", out)
	}
	// A one-line answer is still an array.
	if one := parsedOK(t, SearchChoco, runPSParser(t, "ConvertTo-SearchJson (ConvertFrom-ChocoSearch @('Firefox|161.0.1', 'noise line', '|1.0', 'bad id|1.0'))", "choco-none.txt")); ids(one) != "Firefox" {
		t.Fatalf("%s", ids(one))
	}
}

// Real output of winget search (1.11.510, a GitHub Windows runner, 2026-12-07):
// the first run's progress bars come before the table, the Match column is
// there for a name search and absent for a broad one.
func TestSearchParserWingetOnWindows(t *testing.T) {
	got := parsedOK(t, SearchWinget, runPSParser(t, "ConvertTo-SearchJson (ConvertFrom-WingetSearch $lines)", "winget-7zip.txt"))
	if len(got) != 12 || got[0].ID != "7zip.7zip" || got[0].Name != "7-Zip" || got[0].Version != "26.06" {
		t.Fatalf("%d items, %+v", len(got), got[0])
	}
	if got[1].ID != "Elcomsoft.ArchivePassword" || got[1].Name != "Advanced Archive Password Recovery" || got[1].Version != "4.66.266.6965" {
		t.Fatalf("a name that fills its column: %+v", got[1])
	}
	if got[4].ID != "mcmilk.7zip-zstd-ndm" || got[4].Version != "26.02-v1.5.7-R2" || got[9].ID != "7zip.7zr" || got[9].Version != "26.06" {
		t.Fatalf("%+v %+v", got[4], got[9])
	}
	fire := parsedOK(t, SearchWinget, runPSParser(t, "ConvertTo-SearchJson (ConvertFrom-WingetSearch $lines)", "winget-fire.txt"))
	if len(fire) != 25 || fire[0].ID != "ArrayFire.ArrayFire" || fire[1].Name != "Malwarebytes Windows Firewall Control" || fire[1].ID != "BiniSoft.WindowsFirewallControl" ||
		fire[3].ID != "CrowdSecurity.CrowdSecWindowsFirewallBouncer" || fire[3].Version != "0.0.5" {
		t.Fatalf("%d items, %+v", len(fire), fire[:4])
	}
	if out := runPSParser(t, "ConvertTo-SearchJson (ConvertFrom-WingetSearch $lines)", "winget-none.txt"); out != "[]" {
		t.Fatalf("no results: %q", out)
	}
	// A first run redraws a progress bar with carriage returns, and the header follows its last frame on the same line.
	prog := runPSParser(t, `$cr = [string][char]13; $h = 'Name   Id          Version'; $r = '7-Zip  7zip.7zip   26.06'; ConvertTo-SearchJson (ConvertFrom-WingetSearch @(("  - " + $cr + "  \ " + $cr + " ███▒▒▒  1 KB / 3 MB " + $cr + $h), ('-' * 30), $r))`, "winget-none.txt")
	if p := parsedOK(t, SearchWinget, prog); len(p) != 1 || p[0].ID != "7zip.7zip" || p[0].Version != "26.06" {
		t.Fatalf("%s", prog)
	}
	// A row that a wide character pushed out of its column is read by its tokens.
	wide := runPSParser(t, `$h = 'Name              Id          Version'; $r = '微信 WeChat         Tencent.WeChat 4.0.1'; ConvertTo-SearchJson (ConvertFrom-WingetSearch @($h, ('-' * 40), $r))`, "winget-none.txt")
	if w := parsedOK(t, SearchWinget, wide); len(w) != 1 || w[0].ID != "Tencent.WeChat" || w[0].Version != "4.0.1" {
		t.Fatalf("%s", wide)
	}
}
