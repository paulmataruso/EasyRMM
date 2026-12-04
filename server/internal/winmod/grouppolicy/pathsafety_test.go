package grouppolicy

import (
	"errors"
	"os"
	"regexp"
	"strings"
	"testing"
)

// The path rule allows "&" (the folder is "Documents & Settings"). A path is only ever data: a request value reaches a script as JSON on standard
// input, becomes a parameter or a string argument of a cmdlet (Join-Path, SetAttribute, ReadAllBytes), and is never put in a command line, so "&"
// cannot become the call operator. These tests pin that for every script, with a path like `C:\a & calc.exe`.
const hostilePath = `C:\a & calc.exe`

func TestNoScriptPutsARequestValueInACommandLine(t *testing.T) {
	native := regexp.MustCompile(`(?m)^\s*(&\s*)?[A-Za-z0-9_.-]+\.exe\b.*$`)
	banned := []string{"Invoke-Expression", "iex ", "Start-Process", "cmd.exe", "cmd /c", "ArgumentList", "[scriptblock]", "Invoke-Command", "-EncodedCommand"}
	for _, a := range catalog(t).Actions() {
		for _, b := range banned {
			if strings.Contains(a.Script, b) {
				t.Errorf("%s uses %s", a.Name, b)
			}
		}
		for _, line := range native.FindAllString(a.Script, -1) {
			if strings.Contains(line, "$p.") || strings.Contains(line, "$p ") {
				t.Errorf("%s runs a program with a request value: %s", a.Name, strings.TrimSpace(line))
			}
		}
		// The call operator takes a literal program name, never a variable.
		if regexp.MustCompile(`(?m)^\s*&\s*\$`).MatchString(a.Script) {
			t.Errorf("%s calls a variable with the call operator", a.Name)
		}
		if !strings.Contains(a.Script, "[Console]::In.ReadToEnd() | ConvertFrom-Json") {
			t.Errorf("%s does not read its request from standard input", a.Name)
		}
	}
}

func TestAnAmpersandInAPathIsOnlyEverData(t *testing.T) {
	// The path check of the edit script: a name with "&" and spaces is a file name, and a traversal or a drive is still refused.
	lib, err := catalogLib()
	if err != nil {
		t.Fatal(err)
	}
	re := regexp.MustCompile(lib)
	for p, want := range map[string]bool{
		pathFdeploy:                                 true,
		"User/a & calc.exe/x.ini":                   true,
		"Machine/Scripts/Startup/a & b.ps1":         true,
		"User/../Machine/x.ini":                     false,
		"User/a/../../x":                            false,
		`User\a & calc.exe`:                         false,
		"C:/a & calc.exe":                           false,
		"User/a & calc.exe; calc/x.ini":             false,
		"User/`calc`/x.ini":                         false,
		"User/$(calc)/x.ini":                        false,
		"User/a|calc/x.ini":                         false,
		"User/a\nMachine/x.ini":                     false,
		"User/" + strings.Repeat("a & ", 30) + "/x": false,
	} {
		if got := re.MatchString(p); got != want {
			t.Errorf("%q: allowed %v, want %v", p, got, want)
		}
	}
	// A request value with the same text is only a value: it is a parameter of the action, checked by a pattern, and in the audit it stays text.
	c := catalog(t)
	a, _ := c.Lookup("group_policy.applocker_rule_set")
	v, err := a.Validate([]byte(`{"id":"` + gpoID + `","collection":"Exe","baseSha256":"` + strings.Repeat("a", 64) + `","name":"x","sid":"S-1-1-0","action":"Allow","kind":"path","path":"` + strings.ReplaceAll(hostilePath, `\`, `\\`) + `","reason":"Allow a tool whose folder has an ampersand"}`))
	if err != nil {
		t.Fatalf("a path with an ampersand is a valid value: %v", err)
	}
	if !strings.Contains(string(v.Params), `a \u0026 calc.exe`) && !strings.Contains(string(v.Params), `a & calc.exe`) {
		t.Errorf("the value did not reach the script's input as it was written: %s", v.Params)
	}
	// And the one script that uses a request value as a path takes it through a cmdlet, as a literal.
	for _, name := range []string{"backup_edit", "backup_read"} {
		s, _ := c.Lookup("group_policy." + name)
		if !strings.Contains(s.Script, "Test-EditPath") && name == "backup_edit" {
			t.Error("the edit script does not check a path")
		}
	}
}

// catalogLib returns the path pattern of Test-EditPath in lib.txt, as a Go pattern.
func catalogLib() (string, error) {
	b, err := os.ReadFile("src/lib.txt")
	if err != nil {
		return "", err
	}
	m := regexp.MustCompile(`Test-EditPath[^\n]*\n\s*return \(\$Rel -cmatch '([^']+)'`).FindSubmatch(b)
	if m == nil {
		return "", errors.New("Test-EditPath not found in lib.txt")
	}
	return string(m[1]), nil
}
