package winmod

import (
	"os"
	"path/filepath"
	"regexp"
	"strings"
	"testing"
)

// fnAutomatic matches a generator-prefixed PowerShell automatic or preference variable. The generators (gen.sh) put "fn_" before every
// variable of a shared helper so the AST check's taint follow does not confuse it with a body's; a name PowerShell itself sets must keep
// its name, or the script reads a variable nobody assigns ($fn_LASTEXITCODE once made local_secedit_read fail on every computer).
var fnAutomatic = regexp.MustCompile(`(?i)\$fn_(LASTEXITCODE|env|PSScriptRoot|PSCommandPath|args|input|Error|Matches|PSItem|MyInvocation|PSVersionTable|HOME|PID|Host|PWD|PSBoundParameters|this|ExecutionContext|StackTrace|PSCmdlet|ShellId|IsWindows|NestedPromptLevel|OFS|true|false|null|foreach|switch|\w+Preference)\b`)

func TestNoScriptPrefixesAnAutomaticVariable(t *testing.T) {
	files, err := filepath.Glob("*/scripts/*.ps1")
	if err != nil || len(files) < 100 {
		t.Fatalf("expected the embedded winmod scripts, found %d (%v)", len(files), err)
	}
	more, _ := filepath.Glob("*/*.ps1")
	files = append(files, more...)
	// The Hyper-V module keeps one folder per area under hyperv/ (ADR-0099).
	nested, _ := filepath.Glob("*/*/scripts/*.ps1")
	files = append(files, nested...)
	for _, f := range files {
		b, err := os.ReadFile(f) //nolint:gosec // the repository's own scripts
		if err != nil {
			t.Fatal(err)
		}
		for i, line := range strings.Split(string(b), "\n") {
			if m := fnAutomatic.FindString(line); m != "" {
				t.Errorf("%s:%d: %s is a PowerShell automatic variable and must not carry the fn_ prefix", f, i+1, m)
			}
		}
	}
}

func TestAutomaticVariableGuardCatchesTheBug(t *testing.T) {
	if !fnAutomatic.MatchString("if ($fn_LASTEXITCODE -ne 0) {") || fnAutomatic.MatchString("if ($LASTEXITCODE -ne 0) { $fn_code }") {
		t.Fatal("the pattern must match the prefixed automatic variable and nothing else")
	}
}
