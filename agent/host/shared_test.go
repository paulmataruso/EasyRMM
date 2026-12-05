//go:build !windows

package host

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

// Guard: Protect must never chmod a shared system folder.
func TestProtectRefusesSharedFolders(t *testing.T) {
	for _, d := range []string{"/usr/local/bin", "/usr/local/bin/", "/usr/bin", "/usr/sbin", "/bin", "/sbin", "/usr/local/sbin", "/opt", "/"} {
		if !IsSharedSystemFolder(d) {
			t.Errorf("%s is not seen as shared", d)
		}
		if err := Protect(d); !errors.Is(err, ErrSharedFolder) {
			t.Errorf("Protect(%s) = %v", d, err)
		}
	}
	if IsSharedSystemFolder("/opt/easyrmm") || IsSharedSystemFolder("") {
		t.Error("an own folder is shared")
	}
}

func TestRepairSharedFolderRunsOnce(t *testing.T) {
	if os.Geteuid() != 0 {
		t.Skip("needs root to own the folder as root")
	}
	d := filepath.Join(t.TempDir(), "bin")
	if err := os.Mkdir(d, 0o700); err != nil {
		t.Fatal(err)
	}
	m := filepath.Join(t.TempDir(), "marker")
	if ok, err := RepairSharedFolder(d, m); err != nil || !ok {
		t.Fatalf("repair = %v, %v", ok, err)
	}
	if st, _ := os.Stat(d); st.Mode().Perm() != 0o755 {
		t.Errorf("mode = %v", st.Mode().Perm())
	}
	// An administrator sets 0700 again on purpose: not overridden.
	_ = os.Chmod(d, 0o700)
	if ok, err := RepairSharedFolder(d, m); err != nil || ok {
		t.Fatalf("second = %v, %v", ok, err)
	}
	if st, _ := os.Stat(d); st.Mode().Perm() != 0o700 {
		t.Errorf("mode = %v", st.Mode().Perm())
	}
}

func TestRepairSharedFolderLeavesOtherModes(t *testing.T) {
	d := t.TempDir()
	_ = os.Chmod(d, 0o750)
	m := filepath.Join(t.TempDir(), "marker")
	if ok, err := RepairSharedFolder(d, m); err != nil || ok {
		t.Fatalf("%v %v", ok, err)
	}
	if _, err := os.Stat(m); err != nil {
		t.Error("no marker")
	}
	if st, _ := os.Stat(d); st.Mode().Perm() != 0o750 {
		t.Error("mode changed")
	}
}
