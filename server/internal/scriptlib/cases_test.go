package scriptlib

import (
	"encoding/json"
	"errors"
	"io/fs"
	"os"
	"path"
	"path/filepath"
	"slices"
	"strings"
	"testing"
	"testing/fstest"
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

// folders lists the library's folders on disk as platform/folder.
func folders(t *testing.T) []string {
	t.Helper()
	var out []string
	for _, platform := range []string{Windows, Linux} {
		entries, err := os.ReadDir(filepath.Join("library", platform))
		if errors.Is(err, fs.ErrNotExist) {
			continue
		}
		if err != nil {
			t.Fatal(err)
		}
		for _, e := range entries {
			out = append(out, path.Join(platform, e.Name()))
		}
	}
	return out
}

// Each folder of the library holds to the rules by itself, and each of its
// scripts has a case that runs it. A folder is a subtest, so that one is
// checked without the others:
//
//	go test ./server/internal/scriptlib/ -run 'TestEachFolder/windows/network'
func TestEachFolder(t *testing.T) {
	for _, folder := range folders(t) {
		t.Run(folder, func(t *testing.T) {
			dir := path.Join("library", folder)
			entries, err := os.ReadDir(filepath.FromSlash(dir))
			if err != nil {
				t.Fatal(err)
			}
			one := fstest.MapFS{}
			for _, e := range entries {
				raw, err := os.ReadFile(filepath.Join(filepath.FromSlash(dir), e.Name()))
				if err != nil {
					t.Fatal(err)
				}
				one[path.Join(dir, e.Name())] = &fstest.MapFile{Data: raw}
			}
			scripts, err := load(one, "library")
			if err != nil {
				t.Fatal(err)
			}
			if len(scripts) == 0 {
				t.Fatal("the folder has no script")
			}
			platform, name := path.Split(folder)
			for _, s := range scripts {
				if s.Category == "" || folderOf(s.Category) != name {
					t.Errorf("%s: the category %q belongs in the folder %s", s.Key, s.Category, folderOf(s.Category))
				}
			}
			checkCases(t, strings.TrimSuffix(platform, "/"), name, scripts)
		})
	}
}

// folderOf is the folder of a category: its name in lower case with dashes.
func folderOf(category string) string {
	return strings.ReplaceAll(strings.ToLower(category), " ", "-")
}

// checkCases holds a folder's case file to its form: every case runs a
// script of the folder, every script has a case, and a script with a dry
// run has a case that asks for one.
func checkCases(t *testing.T, platform, folder string, scripts []Script) {
	t.Helper()
	file := filepath.Join("testdata", "cases", platform, folder+".json")
	raw, err := os.ReadFile(file)
	if err != nil {
		t.Fatalf("the folder's scripts have no test cases: %v", err)
	}
	var cases []testCase
	dec := json.NewDecoder(strings.NewReader(string(raw)))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cases); err != nil {
		t.Fatalf("%s: %v", file, err)
	}
	byKey := map[string]Script{}
	for _, s := range scripts {
		byKey[s.Key] = s
	}
	ran, dry := map[string]bool{}, map[string]bool{}
	for i, c := range cases {
		s, ok := byKey[c.Key]
		if !ok {
			t.Errorf("%s case %d: no script of this folder has the key %q", file, i+1, c.Key)
			continue
		}
		switch {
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
		// A dry run that needs a fixture or a role is a manual case that asks
		// for the dry run; one that is always run is marked as what it is.
		if (c.Run == "dry" && !asksDry) || (c.Run == "always" && asksDry) {
			t.Errorf("%s case %d (%s): run \"dry\" and the -WhatIf (--dry-run) argument go together", file, i+1, c.Key)
		}
		if asksDry && !s.DryRun {
			t.Errorf("%s case %d: %s has no dry run", file, i+1, c.Key)
		}
		ran[c.Key] = true
		dry[c.Key] = dry[c.Key] || asksDry
	}
	for _, s := range scripts {
		if !ran[s.Key] {
			t.Errorf("%s has no test case in %s", s.Key, file)
		}
		if s.DryRun && !dry[s.Key] {
			t.Errorf("%s has a dry run and no case that asks for it", s.Key)
		}
	}
}

// No case file is left behind for a folder that is gone.
func TestNoStrayCaseFiles(t *testing.T) {
	have := folders(t)
	for _, platform := range []string{Windows, Linux} {
		listed, err := filepath.Glob(filepath.Join("testdata", "cases", platform, "*.json"))
		if err != nil {
			t.Fatal(err)
		}
		for _, file := range listed {
			folder := path.Join(platform, strings.TrimSuffix(filepath.Base(file), ".json"))
			if !slices.Contains(have, folder) {
				t.Errorf("%s: the library has no folder %s", file, folder)
			}
		}
	}
}
