package keystored

import (
	"errors"
	"os"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

func TestDestroyVersionRemovesAnOldVersionAndKeepsItsNumber(t *testing.T) {
	k, code := readyKeystoreWithCode(t)
	// The one in use cannot be destroyed, and neither can a pending one.
	if _, err := k.DestroyVersion(1, code); err == nil {
		t.Fatal("the version in use was destroyed")
	}
	v2, bf, err := k.NewVersion()
	if err != nil || v2 != 2 {
		t.Fatal(v2, err)
	}
	if _, err := k.DestroyVersion(1, code); err == nil {
		t.Fatal("version 1 was destroyed while 2 is only pending")
	}
	if _, err := k.VerifyRecovery(bf, code); err != nil {
		t.Fatal(err)
	}
	// A wrong code destroys nothing and is counted.
	if _, err := k.DestroyVersion(1, []byte("wrong-code")); err == nil {
		t.Fatal("a wrong recovery code destroyed a version")
	}
	if _, err := os.Stat(k.blobPath(1)); err != nil {
		t.Fatal("the sealed key went with a wrong code")
	}
	if _, err := k.DestroyVersion(7, code); err == nil {
		t.Fatal("a version that does not exist was destroyed")
	}
	if got, err := k.DestroyVersion(1, code); err != nil || got != 1 {
		t.Fatalf("destroy: %d %v", got, err)
	}
	for _, name := range []string{k.blobPath(1), bundlePath(k.opts.Dir, 1)} {
		if _, err := os.Stat(name); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s is still there: %v", name, err)
		}
	}
	st := k.Status()
	if len(st.Versions) != 1 || st.Versions[0].Version != 2 || st.Primary != 2 || len(st.Destroyed) != 1 || st.Destroyed[0].Version != 1 {
		t.Fatalf("status after: %+v", st)
	}
	// The number is not made again, and a restart still opens the keystore.
	if v3, _, err := k.NewVersion(); err != nil || v3 != 3 {
		t.Fatalf("next version: %d %v", v3, err)
	}
	if _, _, err := k.RewrapOrgKey("org1", "key1", "escrow", "v1.AAAA"); err == nil {
		t.Fatal("a key wrapped by a destroyed version was re-wrapped")
	}
	_, entries, _ := k.LogSince(0, 100)
	var logged bool
	for _, e := range entries {
		logged = logged || (e.Op == keystore.OpDestroyVersion && strings.Contains(e.Record, "v1"))
	}
	if !logged {
		t.Fatal("the destruction wrote no log line")
	}
	again, err := Open(Options{Dir: k.opts.Dir, Mode: keystore.ModeFile})
	if err != nil {
		t.Fatal(err)
	}
	if s := again.Status(); len(s.Destroyed) != 1 || s.Primary != 2 {
		t.Fatalf("after a restart: %+v", s)
	}
}

// TestRestoreKeepsDestroyedVersions: a restore in place of a keystore that
// cannot open keeps the record of a destroyed version, so its number is not
// made again.
func TestRestoreKeepsDestroyedVersions(t *testing.T) {
	dir := t.TempDir()
	k, rc := finished(t, dir, keystore.ModePassphrase)
	addVersion(t, k, 2)
	if _, err := k.DestroyVersion(1, rc); err != nil {
		t.Fatalf("destroy: %v", err)
	}
	k.Close()
	sealed := openPlain(t, dir, nil)
	if err := sealed.Restore(keystore.ModePassphrase, []byte(testPass), rc, nil); err != nil {
		t.Fatalf("restore in place: %v", err)
	}
	if s := sealed.Status(); len(s.Destroyed) != 1 || s.Destroyed[0].Version != 1 || len(s.LostVersions) != 0 {
		t.Fatalf("after a restore in place: %+v", s)
	}
	if v, _, err := sealed.NewVersion(); err != nil || v != 3 {
		t.Fatalf("next version after a restore: %d %v", v, err)
	}
}
