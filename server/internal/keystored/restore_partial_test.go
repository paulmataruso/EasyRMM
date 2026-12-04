package keystored

import (
	"os"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// twoVersions is a finished passphrase keystore with a second KEK version made
// and confirmed.
func twoVersions(t *testing.T, dir string) (*Keystore, []byte) {
	t.Helper()
	k, rc := finished(t, dir, keystore.ModePassphrase)
	return k, rc
}

func addVersion(t *testing.T, k *Keystore, v int) {
	t.Helper()
	if _, _, err := k.NewVersion(); err != nil {
		t.Fatal(err)
	}
	if _, err := k.Bundle(v); err != nil {
		t.Fatal(err)
	}
	if _, err := k.ConfirmRecovery(v); err != nil {
		t.Fatal(err)
	}
}

// TestPartialRestore: a restore that brings back only some KEK versions. What
// the left-out version wrapped stays unreadable and the status names the
// version as lost; a new version never takes its number; a restart keeps the
// record.
func TestPartialRestore(t *testing.T) {
	old, rc := twoVersions(t, t.TempDir())
	first := escrowUnder(t, old, "key1")
	addVersion(t, old, 2)
	second := escrowUnder(t, old, "key2")
	file, err := old.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	old.Close()

	dir := t.TempDir()
	fresh := openPlain(t, dir, nil)
	if err := fresh.RestorePartial(keystore.ModePassphrase, []byte(testPass), rc, file, Selection{Versions: []int{3}}); code(t, err) != keystore.CodeVersionLost {
		t.Fatalf("a version no bundle has: %v", err)
	}
	if st := fresh.Status(); st.State != keystore.StateUninitialised {
		t.Fatalf("a refused partial restore set the keystore up: %+v", st)
	}
	if err := fresh.RestorePartial(keystore.ModePassphrase, []byte(testPass), rc, file, Selection{Versions: []int{2}}); err != nil {
		t.Fatalf("partial restore: %v", err)
	}
	st := fresh.Status()
	if st.State != keystore.StateUnsealed || len(st.Versions) != 1 || st.Versions[0].Version != 2 || len(st.LostVersions) != 1 || st.LostVersions[0] != 1 {
		t.Fatalf("after the partial restore: %+v", st)
	}
	if !opens(t, fresh, second) {
		t.Error("the restored version does not open its keys")
	}
	if opens(t, fresh, first) {
		t.Error("a key of the version left out opens")
	}
	if v, _, err := fresh.NewVersion(); err != nil || v != 3 {
		t.Fatalf("a new version after a partial restore: %d %v", v, err)
	}
	fresh.Close()
	restarted := openPlain(t, dir, nil)
	if err := restarted.Unseal([]byte(testPass)); err != nil {
		t.Fatal(err)
	}
	if st := restarted.Status(); len(st.LostVersions) != 1 || st.LostVersions[0] != 1 {
		t.Errorf("after a restart the lost version is forgotten: %+v", st)
	}

	// The lost version is brought back later, into the open keystore.
	other, err := NewRecoveryCode()
	if err != nil {
		t.Fatal(err)
	}
	if err := restarted.RestoreLost(other, file); code(t, err) != keystore.CodeDenied {
		t.Errorf("another code: %v", err)
	}
	if err := restarted.RestoreLost(rc, nil); code(t, err) != keystore.CodeBadRequest {
		t.Errorf("no file: %v", err)
	}
	if err := restarted.RestoreLost(rc, file); err != nil {
		t.Fatalf("restore of the lost version: %v", err)
	}
	if st := restarted.Status(); len(st.LostVersions) != 0 || len(st.Versions) != 3 {
		t.Errorf("after bringing it back: %+v", st)
	}
	if !opens(t, restarted, first) || !opens(t, restarted, second) {
		t.Error("the keys of the brought-back version do not open")
	}
	if err := restarted.RestoreLost(rc, file); code(t, err) != keystore.CodeRefused {
		t.Errorf("nothing is lost any more: %v", err)
	}
	restarted.Close()
	again := openPlain(t, dir, nil)
	if err := again.Unseal([]byte(testPass)); err != nil {
		t.Fatal(err)
	}
	if st := again.Status(); len(st.LostVersions) != 0 || len(st.Versions) != 3 || !opens(t, again, first) {
		t.Errorf("after a restart: %+v", st)
	}
}

// TestRestoreLostCountsWrongCodes: bringing lost versions back from the console
// is locked out after repeated wrong codes, like every other code entry.
func TestRestoreLostCountsWrongCodes(t *testing.T) {
	old, rc := twoVersions(t, t.TempDir())
	addVersion(t, old, 2)
	file, err := old.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	old.Close()
	fresh := openPlain(t, t.TempDir(), nil)
	if err := fresh.RestorePartial(keystore.ModePassphrase, []byte(testPass), rc, file, Selection{Versions: []int{2}}); err != nil {
		t.Fatal(err)
	}
	other, err := NewRecoveryCode()
	if err != nil {
		t.Fatal(err)
	}
	for i := 0; i < WrongAttempts; i++ {
		if err := fresh.RestoreLost(other, file); code(t, err) != keystore.CodeDenied {
			t.Fatalf("wrong code %d: %v", i, err)
		}
	}
	if err := fresh.RestoreLost(rc, file); err == nil || code(t, err) == "" {
		t.Fatalf("the right code during the lock-out: %v", err)
	}
	if st := fresh.Status(); len(st.LostVersions) != 1 {
		t.Errorf("a locked-out restore changed the keystore: %+v", st)
	}
}

// TestPartialRestoreWithoutAnOwnBundle: a keystore that cannot open and has
// lost one bundle is refused as a whole restore, and with Partial it brings
// back the version it can and says which one is lost.
func TestPartialRestoreWithoutAnOwnBundle(t *testing.T) {
	dir := t.TempDir()
	k, rc := twoVersions(t, dir)
	addVersion(t, k, 2)
	k.Close()
	if err := os.Remove(bundlePath(dir, 1)); err != nil {
		t.Fatal(err)
	}
	k = openPlain(t, dir, nil)
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, nil); code(t, err) != keystore.CodeVersionLost {
		t.Fatalf("whole restore: %v", err)
	}
	if err := k.RestorePartial(keystore.ModePassphrase, []byte(testPass), rc, nil, Selection{Partial: true}); err != nil {
		t.Fatalf("partial restore: %v", err)
	}
	st := k.Status()
	if st.State != keystore.StateUnsealed || len(st.Versions) != 1 || st.Versions[0].Version != 2 || len(st.LostVersions) != 1 || st.LostVersions[0] != 1 {
		t.Fatalf("status: %+v", st)
	}
}
