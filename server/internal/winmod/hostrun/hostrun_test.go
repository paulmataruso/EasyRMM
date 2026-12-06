package hostrun

import (
	"os"
	"os/exec"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

func read(t *testing.T, path string) string {
	t.Helper()
	b, err := os.ReadFile(filepath.FromSlash(path)) //nolint:gosec // the repository's own sources
	if err != nil {
		t.Fatal(err)
	}
	return strings.ReplaceAll(string(b), "\r\n", "\n")
}

var (
	defined = regexp.MustCompile(`(?m)^function\s+([A-Za-z][A-Za-z0-9-]*)`)
	called  = regexp.MustCompile(`\b((?:Get|Set|Test|New|Remove|Open|Read|Write|Lock|Unlock|Initialize|Register)-HostRun[A-Za-z0-9]*)\b`)
)

func functions(src string) map[string]int {
	out := map[string]int{}
	for _, m := range defined.FindAllStringSubmatch(src, -1) {
		out[m[1]]++
	}
	return out
}

// A function is defined once in the library and once in the keep-or-revert text; no name is in both.
func TestEveryFunctionIsDefinedOnce(t *testing.T) {
	lib, change := functions(Lib), functions(Change)
	if len(lib) < 30 || len(change) < 20 {
		t.Fatalf("found %d and %d functions", len(lib), len(change))
	}
	for n, c := range lib {
		if c != 1 {
			t.Errorf("lib.txt defines %s %d times", n, c)
		}
		if change[n] != 0 {
			t.Errorf("%s is in both lib.txt and change.txt", n)
		}
	}
	for n, c := range change {
		if c != 1 {
			t.Errorf("change.txt defines %s %d times", n, c)
		}
	}
}

// Every hostrun helper that any source calls is defined: the Hyper-V wrappers in hvlib, and change.txt.
func TestNoHelperIsCalledThatIsNotDefined(t *testing.T) {
	all := map[string]bool{}
	for n := range functions(Lib) {
		all[n] = true
	}
	for n := range functions(Change) {
		all[n] = true
	}
	for _, p := range []string{"src/lib.txt", "src/change.txt", "../hyperv/hvlib/src/lib.txt", "../hyperv/ops/src/lib.txt", "../hyperv/ops/runner/_hvrun.ps1"} {
		for _, m := range called.FindAllStringSubmatch(read(t, p), -1) {
			if !all[m[1]] {
				t.Errorf("%s calls %s, which no hostrun file defines", p, m[1])
			}
		}
	}
}

// What a computer already has from Hyper-V stays as it was: the paths, the names and the access lists (ADR-0099 section 1b.5).
func TestHyperVNamesAreUnchanged(t *testing.T) {
	hv := read(t, "../hyperv/hvlib/src/lib.txt")
	for _, want := range []string{
		"function Get-RunnerTaskName { return '" + HyperVRunnerTask + "' }",
		"Lock-HostRun 'HyperV'",
		"Get-HostRunFolder 'HyperV'",
		"'hvrun-' + $Sha.Substring(0, 8) + '.ps1'",
		"'HvRunSha'",
		"@('Ops', 'Tombstones', 'Hold')",
		"Test-HostRunRunning 'HyperV'",
	} {
		if !strings.Contains(hv, want) {
			t.Errorf("hvlib no longer has %q", want)
		}
	}
	for _, want := range []string{
		"'" + FolderACL + "'",
		"'" + RegistryACL + "'",
		"'" + HyperVMutex + "'",
		"('Global\\EasyRMM-' + $Root)",
		"'SOFTWARE\\EasyRMM\\' + $Root",
		"('EasyRMM\\' + $Root)",
		"'Global\\EasyRMM-' + $Root + '-Runner'",
		"{exit 9}",
	} {
		if !strings.Contains(Lib, want) {
			t.Errorf("lib.txt no longer has %q", want)
		}
	}
	if ChangeMutex != `Global\EasyRMM-Change` || RootChange != "Change" || RootCA != "CA" || ExitTampered != 9 {
		t.Error("a constant changed")
	}
}

// The names the server and the agent read are the ones the PowerShell writes.
func TestStatesAndCodesAreWhatChangeTxtWrites(t *testing.T) {
	for _, s := range []string{StateArming, StateArmed, StateKept, StateReverting, StateReverted, StateRevertFailed, StateUnknown} {
		if !strings.Contains(Change, "'"+s+"'") {
			t.Errorf("change.txt never writes the state %q", s)
		}
	}
	for _, c := range []string{CodeRevertPending, CodeRevertUnavailable, CodeAlreadyStarted, CodeKept, CodeReverting, CodeRevertDue} {
		if !strings.Contains(Change, "'"+c+"'") {
			t.Errorf("change.txt never answers %q", c)
		}
	}
	if !strings.Contains(Change, "$code = 'already_reverted'") {
		t.Errorf("change.txt never answers %q", CodeAlreadyReverted)
	}
	for _, r := range []string{ReasonAllSigned, ReasonFilesChanged, ReasonFolderACL, ReasonNotArmed, ReasonProbeFailed} {
		if !strings.Contains(Change, "'"+r+"'") {
			t.Errorf("change.txt never gives the reason %q", r)
		}
	}
	if !strings.Contains(Change, "'"+ChangeTaskPrefix) {
		t.Error("the change's task has another name")
	}
}

// Only Remove-HostRunFile deletes a file or a folder; the registry helpers delete keys.
func TestOnlyOneHelperDeletes(t *testing.T) {
	deleting := regexp.MustCompile(`(?i)\bRemove-Item\b|\]::Delete\(|\.Delete\(`)
	for _, f := range []string{"src/lib.txt", "src/change.txt", "src/runner_head.txt", "src/runner_tail.txt"} {
		fn := ""
		for i, line := range strings.Split(read(t, f), "\n") {
			if m := defined.FindStringSubmatch(line); m != nil {
				fn = m[1]
			}
			code, _, _ := strings.Cut(line, " #")
			if strings.HasPrefix(strings.TrimSpace(code), "#") || !deleting.MatchString(code) {
				continue
			}
			if fn != "Remove-HostRunFile" {
				t.Errorf("%s:%d deletes from %s: %s", f, i+1, fn, strings.TrimSpace(line))
			}
		}
	}
}

// The hardening script carries Test-ChangeBusy byte for byte: it has no library, and it must agree with the runner on what an open
// change is.
func TestHardeningCopiesTestChangeBusy(t *testing.T) {
	fn := regexp.MustCompile(`(?ms)^function Test-ChangeBusy \{\n.*?^\}\n`)
	want := fn.FindString(Change)
	if want == "" {
		t.Fatal("change.txt has no Test-ChangeBusy")
	}
	got := fn.FindString(read(t, "../../jobs/hardening/windows.ps1"))
	if got != want {
		t.Errorf("hardening/windows.ps1 has another Test-ChangeBusy than hostrun's:\n%s", got)
	}
	win := read(t, "../../jobs/hardening/windows.ps1")
	if !strings.Contains(win, "-contains $ErMode -and (Test-ChangeBusy)") || !strings.Contains(win, "revert_pending:") {
		t.Error("hardening apply and undo no longer refuse while a change is armed")
	}
}

// Test-ChangeBusy must not need anything of the library: it is copied into a script that has none.
func TestChangeBusyIsSelfContained(t *testing.T) {
	fn := regexp.MustCompile(`(?ms)^function Test-ChangeBusy \{\n.*?^\}\n`).FindString(Change)
	for _, n := range []string{"Get-Prop", "Get-HostRun", "Read-HostRun", "ConvertTo-UtcTime", "Stop-With", "Lock-"} {
		if strings.Contains(fn, n) {
			t.Errorf("Test-ChangeBusy uses %s", n)
		}
	}
}

// The runner file of the test module is what src/ builds (the CI check), and prefix.py renames what gen.sh needs it to.
func TestGenCheck(t *testing.T) {
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3")
	}
	if out, err := exec.Command("bash", "gen.sh", "--check").CombinedOutput(); err != nil { //nolint:gosec // the repository's own script
		t.Fatalf("gen.sh --check: %v\n%s", err, out)
	}
}

func TestPrefixRenamesVariablesButNotTheAutomaticOnes(t *testing.T) {
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3")
	}
	cmd := exec.Command("python3", "-I", "prefix.py") //nolint:gosec // the repository's own script
	cmd.Stdin = strings.NewReader("function F($a, [string]$b) { $_ ; $p.x; $version; $null; $env:X; $LASTEXITCODE; Get-X @splat; \"$a\" }\n")
	out, err := cmd.Output()
	if err != nil {
		t.Fatal(err)
	}
	const want = "function F($fn_a, [string]$fn_b) { $_ ; $p.x; $version; $null; $env:X; $LASTEXITCODE; Get-X @fn_splat; \"$fn_a\" }\n"
	if string(out) != want {
		t.Errorf("prefix.py wrote\n%s\nwant\n%s", out, want)
	}
}

// The runner's head gives the library its one outside function, and the tail runs the change.
func TestRunnerParts(t *testing.T) {
	if !strings.Contains(RunnerHead, "function Stop-With") {
		t.Error("the runner's head does not define Stop-With")
	}
	if !strings.Contains(RunnerTail, "Invoke-ChangeRunner $ChangeOpId") {
		t.Error("the runner's tail does not run the change")
	}
	for _, f := range []string{"Initialize-HostRunRegistry", "Register-HostRunTask", "Get-HostRunCommand"} {
		if !strings.Contains(Lib, "function "+f) {
			t.Errorf("lib.txt lacks %s", f)
		}
	}
}

// The monotonic clock is Stopwatch's 64-bit timestamp: Environment.TickCount is an Int32 that goes negative after 24.9 days and wraps
// after 49.7.
func TestNoInt32TickCount(t *testing.T) {
	for name, src := range map[string]string{"lib.txt": Lib, "change.txt": Change} {
		for i, line := range strings.Split(src, "\n") {
			code, _, _ := strings.Cut(line, " #")
			if !strings.HasPrefix(strings.TrimSpace(code), "#") && strings.Contains(code, "TickCount") {
				t.Errorf("%s:%d uses TickCount: %s", name, i+1, strings.TrimSpace(line))
			}
		}
	}
	if !strings.Contains(Change, "Stopwatch]::GetTimestamp()") {
		t.Error("change.txt does not read the monotonic clock from Stopwatch")
	}
}
