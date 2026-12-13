package quickassist

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
	"unsafe"

	"golang.org/x/sys/windows"
)

func TestBaseSDDL(t *testing.T) {
	if got := baseSDDL(true, "S-1-5-21-1-2-3-1001"); strings.Contains(got, "S-1-5-21") {
		t.Errorf("an elevated runner's folder names the user: %s", got)
	}
	if got := baseSDDL(false, "S-1-5-21-1-2-3-1001"); !strings.Contains(got, "(A;OICI;FA;;;S-1-5-21-1-2-3-1001)") {
		t.Errorf("an unelevated runner's folder lacks the user: %s", got)
	}
	for _, got := range []string{baseSDDL(true, ""), baseSDDL(false, "S-1-5-21-1-2-3-1001")} {
		if !strings.HasPrefix(got, "D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)") {
			t.Errorf("SYSTEM and Administrators first: %s", got)
		}
	}
}

// aces lists the SIDs a folder's DACL names, and whether the DACL is protected from inheritance.
func aces(t *testing.T, path string) (sids []string, protected bool) {
	t.Helper()
	sd, err := windows.GetNamedSecurityInfo(path, windows.SE_FILE_OBJECT, windows.DACL_SECURITY_INFORMATION)
	if err != nil {
		t.Fatal(err)
	}
	ctrl, _, err := sd.Control()
	if err != nil {
		t.Fatal(err)
	}
	acl, _, err := sd.DACL()
	if err != nil {
		t.Fatal(err)
	}
	if acl != nil {
		for i := uint32(0); i < uint32(acl.AceCount); i++ {
			var ace *windows.ACCESS_ALLOWED_ACE
			if err := windows.GetAce(acl, i, &ace); err != nil {
				t.Fatal(err)
			}
			sids = append(sids, (*windows.SID)(unsafe.Pointer(&ace.SidStart)).String())
		}
	}
	return sids, ctrl&windows.SE_DACL_PROTECTED != 0
}

// The base folder, and what is made under it, can be read by no ordinary user: no entry for Users, Everyone or Authenticated Users
// (a folder under ProgramData inherits read access for BUILTIN\Users otherwise).
func TestPrepareBaseKeepsOtherUsersOut(t *testing.T) {
	base := filepath.Join(t.TempDir(), "QuickAssist")
	if err := PrepareBase(base); err != nil {
		t.Fatal(err)
	}
	if err := PrepareBase(base); err != nil {
		t.Fatalf("a second call: %v", err)
	}
	sub := filepath.Join(base, "easyrmm-qa-test")
	if err := os.Mkdir(sub, 0o700); err != nil {
		t.Fatal(err)
	}
	for _, dir := range []string{base, sub} {
		sids, protected := aces(t, dir)
		if dir == base && !protected {
			t.Errorf("%s: the DACL is not protected from inheritance", dir)
		}
		if len(sids) == 0 {
			t.Errorf("%s: no entries", dir)
		}
		for _, bad := range []string{"S-1-5-32-545", "S-1-1-0", "S-1-5-11"} {
			for _, s := range sids {
				if s == bad {
					t.Errorf("%s: an entry for %s (%v)", dir, bad, sids)
				}
			}
		}
	}
}
