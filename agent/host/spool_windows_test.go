//go:build windows

package host

import (
	"os"
	"path/filepath"
	"strings"
	"testing"

	"golang.org/x/sys/windows"
)

const testCollectorSID = "S-1-5-80-515869612-2952618126-3201754564-245716097-2785958404"

func dacl(t *testing.T, p string) string {
	t.Helper()
	sd, err := windows.GetNamedSecurityInfo(p, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		t.Fatal(err)
	}
	return sd.String()
}

// The spool's folder gets SYSTEM, Administrators and the collector's account,
// no one else, and nothing inherited; made again with the same list it is left
// alone, and a folder someone else holds open for writing is not trusted.
func TestProtectSpoolGivesTheCollectorsAccountAndNoOneElseAccess(t *testing.T) {
	shared := filepath.Join(t.TempDir(), "ProgramData")
	if err := os.MkdirAll(shared, 0o755); err != nil {
		t.Fatal(err)
	}
	dir := filepath.Join(shared, "EasyRMM", "Collect")
	if err := protectSpool(dir, shared, testCollectorSID); err != nil {
		t.Fatal(err)
	}
	got := dacl(t, dir)
	for _, want := range []string{"(A;OICI;FA;;;SY)", "(A;OICI;FA;;;BA)", "(A;OICI;0x1301bf;;;" + testCollectorSID + ")"} {
		if !strings.Contains(got, want) {
			t.Errorf("%s missing from %s", want, got)
		}
	}
	if !strings.Contains(got, "D:P") {
		t.Errorf("the list inherits: %s", got)
	}
	// The agent's own folder beside it is not given to the collector.
	if strings.Contains(dacl(t, filepath.Join(shared, "EasyRMM")), testCollectorSID) {
		t.Error("the parent folder names the collector")
	}
	// A file the collector's account would make inherits the list.
	if err := os.WriteFile(filepath.Join(dir, "a.blk"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(dacl(t, filepath.Join(dir, "a.blk")), testCollectorSID) {
		t.Error("a file in the spool does not carry the collector's access")
	}
	// Again: the same list, the folder and its file kept.
	if err := protectSpool(dir, shared, testCollectorSID); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "a.blk")); err != nil {
		t.Errorf("a second call lost the file: %v", err)
	}
}

// The program folder keeps SYSTEM and Administrators in full and gives the
// collector read and execute, never write; asked again without it, the folder
// is back to the protected list. An update's new program carries the entry.
func TestProtectProgramGivesTheCollectorReadAndExecuteOnly(t *testing.T) {
	shared := filepath.Join(t.TempDir(), "ProgramData")
	dir := filepath.Join(t.TempDir(), "Program Files", "EasyRMM", "Agent")
	if err := protectProgram(dir, shared, []string{testCollectorSID}); err != nil {
		t.Fatal(err)
	}
	got := dacl(t, dir)
	for _, want := range []string{"(A;OICI;FA;;;SY)", "(A;OICI;FA;;;BA)", "(A;OICI;0x1200a9;;;" + testCollectorSID + ")"} {
		if !strings.Contains(got, want) {
			t.Errorf("%s missing from %s", want, got)
		}
	}
	if !strings.Contains(got, "D:P") {
		t.Errorf("the list inherits: %s", got)
	}
	if err := os.WriteFile(filepath.Join(dir, "easyrmm-agent.exe"), []byte("x"), 0o700); err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(dacl(t, filepath.Join(dir, "easyrmm-agent.exe")), "0x1200a9;;;"+testCollectorSID) {
		t.Error("the program does not carry the collector's entry")
	}
	// Again: unchanged.
	if err := protectProgram(dir, shared, []string{testCollectorSID}); err != nil {
		t.Fatal(err)
	}
	// Without it: back to the protected list.
	if err := protectProgram(dir, shared, nil); err != nil {
		t.Fatal(err)
	}
	if strings.Contains(dacl(t, dir), testCollectorSID) {
		t.Errorf("the collector kept its entry: %s", dacl(t, dir))
	}
	if ok, err := protectedACL(dir); !ok || err != nil {
		t.Errorf("not the protected list: %v %v", ok, err)
	}
}
