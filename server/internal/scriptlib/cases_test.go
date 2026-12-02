package scriptlib

import (
	"encoding/json"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"testing"
)

// testCase is one run of a script on a test computer
// (testdata/cases/<platform>/<category folder>.json, read by
// scripts/dev/script-library/).
type testCase struct {
	Key            string   `json:"key"`
	File           string   `json:"file"`
	Args           []string `json:"args,omitempty"`
	Expect         []int    `json:"expect"`
	TimeoutSeconds int      `json:"timeoutSeconds"`
	// Run is always, dry or manual (docs/development/script-library.md).
	Run  string `json:"run"`
	Note string `json:"note,omitempty"`
	// StderrOK says the script writes to standard error in this case by
	// design, as when it refuses its arguments.
	StderrOK bool `json:"stderrOk,omitempty"`
}

// Every script has a case that runs it, in the file of its folder; a
// script with a dry run has a case that asks for one; and no case names a
// script that is not there.
func TestEveryScriptHasACase(t *testing.T) {
	scripts, err := load(files, "library")
	if err != nil {
		t.Fatal(err)
	}
	byKey := map[string]Script{}
	where := map[string]string{}
	for _, s := range scripts {
		byKey[s.Key] = s
	}
	for _, platform := range []string{Windows, Linux} {
		folders, err := os.ReadDir(filepath.Join("library", platform))
		if err != nil {
			continue
		}
		for _, folder := range folders {
			raw, err := os.ReadFile(filepath.Join("library", platform, folder.Name(), "index.json"))
			if err != nil {
				t.Fatal(err)
			}
			var entries []Entry
			if err := json.Unmarshal(raw, &entries); err != nil {
				t.Fatal(err)
			}
			for _, e := range entries {
				where[e.Key] = path.Join(platform, folder.Name())
			}
		}
	}
	ran, dry := map[string]bool{}, map[string]bool{}
	for _, platform := range []string{Windows, Linux} {
		listed, err := filepath.Glob(filepath.Join("testdata", "cases", platform, "*.json"))
		if err != nil {
			t.Fatal(err)
		}
		for _, file := range listed {
			raw, err := os.ReadFile(file)
			if err != nil {
				t.Fatal(err)
			}
			var cases []testCase
			dec := json.NewDecoder(strings.NewReader(string(raw)))
			dec.DisallowUnknownFields()
			if err := dec.Decode(&cases); err != nil {
				t.Fatalf("%s: %v", file, err)
			}
			folder := strings.TrimSuffix(filepath.Base(file), ".json")
			for i, c := range cases {
				s, ok := byKey[c.Key]
				switch {
				case !ok:
					t.Errorf("%s case %d: no script has the key %q", file, i+1, c.Key)
					continue
				case where[c.Key] != path.Join(platform, folder):
					t.Errorf("%s case %d: %s is in %s; its cases belong in that folder's file", file, i+1, c.Key, where[c.Key])
				case c.File != path.Join(folder, s.File):
					t.Errorf("%s case %d: file %q, want %q", file, i+1, c.File, path.Join(folder, s.File))
				case len(c.Expect) == 0:
					t.Errorf("%s case %d (%s): no expected exit code", file, i+1, c.Key)
				case c.TimeoutSeconds < 10 || c.TimeoutSeconds > s.TimeoutSeconds:
					t.Errorf("%s case %d (%s): a case's timeout is 10 seconds to the script's own %d", file, i+1, c.Key, s.TimeoutSeconds)
				case !slices.Contains([]string{"always", "dry", "manual"}, c.Run):
					t.Errorf("%s case %d (%s): run %q is not always, dry or manual", file, i+1, c.Key, c.Run)
				case c.Run == "manual" && c.Note == "":
					t.Errorf("%s case %d (%s): a manual case says in its note why a person must run it", file, i+1, c.Key)
				}
				asksDry := slices.Contains(c.Args, "-WhatIf") || slices.Contains(c.Args, "--dry-run")
				if (c.Run == "dry") != asksDry {
					t.Errorf("%s case %d (%s): run \"dry\" and the -WhatIf (--dry-run) argument go together", file, i+1, c.Key)
				}
				if asksDry && !s.DryRun {
					t.Errorf("%s case %d: %s has no dry run", file, i+1, c.Key)
				}
				ran[c.Key] = true
				dry[c.Key] = dry[c.Key] || asksDry
			}
		}
	}
	for _, s := range scripts {
		if !ran[s.Key] {
			t.Errorf("%s has no test case in testdata/cases/%s.json", s.Key, where[s.Key])
		}
		if s.DryRun && !dry[s.Key] {
			t.Errorf("%s has a dry run and no case that asks for it", s.Key)
		}
	}
}
