package grouppolicy

import (
	"os"
	"regexp"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/secedit"
)

// The file is the version one example of [MS-GPFR] section 4.3, with the spaces the example has.
const fdeploySample = "[version]\r\nversion=100\r\n[Folder_Redirection]\r\n" +
	"{1777F761-68AD-4D8A-87BD-30B759FA33DD}=S-1-1-0;\r\n" +
	"{33E28130-4E1E-4676-835A-98395C3BC3BB}=S-1-1-0;\r\n" +
	"{FDD39AD0-238F-46AF-ADB4-6C85480369C7}=S-1-1-0;\r\n" +
	"{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}=S-1-1-0; S-1-2-0\r\n" +
	"[{1777F761-68AD-4D8A-87BD-30B759FA33DD}_S-1-1-0]\r\nFlags=2001\r\n" +
	"[{33E28130-4E1E-4676-835A-98395C3BC3BB}_S-1-1-0]\r\nFlags=1001\r\nFullPath=\\\\FileServer1\\FR\\%USERNAME%\\Pictures\r\n" +
	"[{FDD39AD0-238F-46AF-ADB4-6C85480369C7}_S-1-1-0]\r\nFlags=1001\r\nFullPath=\\\\FileServer1\\%USERNAME%\\Documents\r\n" +
	"[{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}_S-1-1-0]\r\nFlags=1001\r\nFullPath=\\\\FileServer1\\%USERNAME%\\Appdata\r\n" +
	"[{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}_S-1-2-0]\r\nFlags=4001\r\nFullPath=\\\\FileServer1\\%USERNAME%\\AppData\r\nExcludeFolders=625B53C3-AB48-4EC1-BA1F-A1EF4146FC19\r\n"

const documents = "{FDD39AD0-238F-46AF-ADB4-6C85480369C7}"

func TestRedirectionModelReadsTheSpecificationsExample(t *testing.T) {
	files := map[string][]byte{pathFdeploy: secedit.Encode(fdeploySample, secedit.UTF16LE)}
	m, err := BuildRedirectModel(&BackupRead{}, files)
	if err != nil {
		t.Fatal(err)
	}
	if !m.HasFile || len(m.Entries) != 5 {
		t.Fatalf("%+v", m.Entries)
	}
	byKey := map[string]RedirectEntry{}
	for _, e := range m.Entries {
		byKey[e.FolderName+"/"+e.SID] = e
	}
	if e := byKey["Documents/S-1-1-0"]; e.Mode != "path" || e.FullPath != `\\FileServer1\%USERNAME%\Documents` || !e.MoveContents {
		t.Errorf("%+v", e)
	}
	if e := byKey["Favorites/S-1-1-0"]; e.Mode != "local" || !e.MoveContents {
		t.Errorf("%+v", e)
	}
	if e := byKey["AppData (Roaming)/S-1-2-0"]; e.Mode != "other" || len(e.ExcludeFolders) != 1 {
		t.Errorf("%+v", e)
	}
	if empty, _ := BuildRedirectModel(&BackupRead{}, map[string][]byte{}); empty.HasFile || len(empty.Entries) != 0 {
		t.Error("a GPO with no file shows entries")
	}
}

func TestRedirectionEditKeepsWhatItDoesNotKnow(t *testing.T) {
	files := map[string][]byte{pathFdeploy: secedit.Encode(fdeploySample, secedit.UTF16LE)}
	out, err := BuildEdit(EditRequest{Area: AreaRedirection, Redirection: []RedirectEdit{
		{Op: "set", Folder: documents, SID: "S-1-1-0", Mode: "path", FullPath: `\\files\home$\%USERNAME%\Documents`, MoveContents: true, Exclusive: true},
		{Op: "set", Folder: documents, SID: "S-1-5-21-1-2-3-1105", Mode: "local"},
		{Op: "remove", Folder: "{33E28130-4E1E-4676-835A-98395C3BC3BB}", SID: "S-1-1-0"},
	}}, files)
	if err != nil {
		t.Fatal(err)
	}
	u := unpack(t, out)
	text, enc, err := secedit.Decode(u.files[pathFdeploy])
	if err != nil || enc != secedit.UTF16LE {
		t.Fatalf("the file's encoding was not kept: %v %v", enc, err)
	}
	for _, want := range []string{
		"[version]\r\nversion=100\r\n", "{FDD39AD0-238F-46AF-ADB4-6C85480369C7}=S-1-1-0;S-1-5-21-1-2-3-1105;\r\n",
		"[{FDD39AD0-238F-46AF-ADB4-6C85480369C7}_S-1-1-0]\r\nFlags=1011\r\nFullPath=\\\\files\\home$\\%USERNAME%\\Documents\r\n",
		"[{FDD39AD0-238F-46AF-ADB4-6C85480369C7}_S-1-5-21-1-2-3-1105]\r\nFlags=2000\r\n",
		"{3EB685DB-65F9-4CF6-A03A-E3EF65729F3D}=S-1-1-0; S-1-2-0\r\n", "ExcludeFolders=625B53C3-AB48-4EC1-BA1F-A1EF4146FC19\r\n",
	} {
		if !strings.Contains(text, want) {
			t.Errorf("%q missing from\n%s", want, text)
		}
	}
	for _, gone := range []string{"{33E28130-4E1E-4676-835A-98395C3BC3BB}"} {
		if strings.Contains(text, gone) {
			t.Errorf("%s is still there", gone)
		}
	}
	if len(u.manifest.Files) != 1 || u.manifest.Files[0].Path != pathFdeploy {
		t.Errorf("%+v", u.manifest)
	}
}

// Import-GPO ignores a file its backup does not list, so the first redirection of a GPO is made in the console (found on a test domain).
func TestTheFirstRedirectionIsNotMadeHere(t *testing.T) {
	_, err := BuildEdit(EditRequest{Area: AreaRedirection, Redirection: []RedirectEdit{
		{Op: "set", Folder: "{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}", SID: "S-1-1-0", Mode: "path", FullPath: `\\srv\desk\%USERNAME%`}}}, map[string][]byte{})
	if err == nil || !strings.Contains(fieldText(err), "Group Policy Management Console") {
		t.Errorf("%v", err)
	}
}

func TestRedirectionAddsAFolderToTheFile(t *testing.T) {
	files := map[string][]byte{pathFdeploy: secedit.Encode(fdeploySample, secedit.UTF16LE)}
	out, err := BuildEdit(EditRequest{Area: AreaRedirection, Redirection: []RedirectEdit{
		{Op: "set", Folder: "{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}", SID: "S-1-1-0", Mode: "path", FullPath: `\\srv\desk\%USERNAME%`, MoveContents: true,
			ExcludeFolders: []string{"{625B53C3-AB48-4EC1-BA1F-A1EF4146FC19}"}},
		{Op: "set", Folder: "{4BD8D571-6D19-48D3-BE97-422220080E43}", SID: "S-1-1-0", Mode: "parent", ParentFolder: documents, RelativePath: `My Music`},
	}}, files)
	if err != nil {
		t.Fatal(err)
	}
	text, _, _ := secedit.Decode(unpack(t, out).files[pathFdeploy])
	for _, want := range []string{"{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}=S-1-1-0;\r\n", "Flags=5001\r\n", "ExcludeFolders={625B53C3-AB48-4EC1-BA1F-A1EF4146FC19}\r\n",
		"Flags=2\r\nParentFolder={FDD39AD0-238F-46AF-ADB4-6C85480369C7}\r\nRelativePath=My Music\r\n"} {
		if !strings.Contains(text, want) {
			t.Errorf("%q missing from\n%s", want, text)
		}
	}
}

func TestRedirectionRefusals(t *testing.T) {
	files := map[string][]byte{pathFdeploy: secedit.Encode(fdeploySample, secedit.UTF16LE)}
	ok := RedirectEdit{Op: "set", Folder: documents, SID: "S-1-1-0", Mode: "path", FullPath: `\\srv\share\%USERNAME%`}
	with := func(f func(*RedirectEdit)) RedirectEdit { e := ok; f(&e); return e }
	for name, e := range map[string]RedirectEdit{
		"a folder that is not one":    with(func(e *RedirectEdit) { e.Folder = "{11111111-2222-3333-4444-555555555555}" }),
		"a folder that is no GUID":    with(func(e *RedirectEdit) { e.Folder = "Documents" }),
		"a group that is no SID":      with(func(e *RedirectEdit) { e.SID = "Everyone" }),
		"a local path":                with(func(e *RedirectEdit) { e.FullPath = `C:\Users\x` }),
		"a path with a line break":    with(func(e *RedirectEdit) { e.FullPath = "\\\\srv\\s\nFlags=1" }),
		"a path with a wildcard":      with(func(e *RedirectEdit) { e.FullPath = `\\srv\s*` }),
		"a mode that is not one":      with(func(e *RedirectEdit) { e.Mode = "none" }),
		"a parent that is the folder": with(func(e *RedirectEdit) { e.Mode, e.ParentFolder = "parent", documents }),
		"a relative path from root": with(func(e *RedirectEdit) {
			e.Mode, e.ParentFolder, e.RelativePath = "parent", "{B4BFCC3A-DB2C-424C-B029-7FE99A87C641}", `\x`
		}),
		"an excluded unknown folder": with(func(e *RedirectEdit) { e.ExcludeFolders = []string{"{11111111-2222-3333-4444-555555555555}"} }),
		"an op that is not one":      with(func(e *RedirectEdit) { e.Op = "wipe" }),
		"removing what is not there": {Op: "remove", Folder: documents, SID: "S-1-5-21-9-9-9-1"},
	} {
		if _, err := BuildEdit(EditRequest{Area: AreaRedirection, Redirection: []RedirectEdit{e}}, files); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if _, err := BuildEdit(EditRequest{Area: AreaRedirection}, files); err == nil {
		t.Error("an empty change was accepted")
	}
}

func TestRedirectionPathPassesThePathCheck(t *testing.T) {
	// The path has a space and an ampersand; the script's check must accept it (lib.txt Test-EditPath) and a traversal must not match.
	lib, err := os.ReadFile("src/lib.txt")
	if err != nil {
		t.Fatal(err)
	}
	m := regexp.MustCompile(`Test-EditPath[^
]*
\s*return \(\$Rel -cmatch '([^']+)'`).FindSubmatch(lib)
	if m == nil {
		t.Fatal("Test-EditPath not found in lib.txt")
	}
	re := regexp.MustCompile(string(m[1]))
	if !re.MatchString(pathFdeploy) {
		t.Error("the redirection file's path is not one the script accepts")
	}
	if re.MatchString("User/../Machine/x.ini") || re.MatchString("User/a&&b/../x") {
		t.Error("a traversal passes the check")
	}
}
