package keystored

import (
	"bytes"
	"os"
	"path/filepath"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

const newPass = "another passphrase long enough"

func reopen(t *testing.T, dir string) *Keystore {
	t.Helper()
	k, err := Open(Options{Dir: dir, HasTPM: func() bool { return false }})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(k.Close)
	return k
}

// TestChangeProtection: a keystore that is open moves from a passphrase to a
// key file, to a new passphrase, and keeps opening what it wrapped, across a
// restart. The old passphrase stops working, no file of the old protection is
// left, and the recovery file still restores it.
func TestChangeProtection(t *testing.T) {
	dir := t.TempDir()
	k, rc := finished(t, dir, keystore.ModePassphrase)
	rec := escrowUnder(t, k, "key1")
	if _, _, err := k.NewVersion(); err != nil {
		t.Fatal(err)
	}

	// A wrong current passphrase is refused, is counted, and changes nothing.
	if c := code(t, k.ChangeProtection(keystore.ModeFile, nil, []byte("not the passphrase at all"))); c != keystore.CodeDenied {
		t.Fatalf("wrong current passphrase: %q", c)
	}
	if c := code(t, k.ChangeProtection(keystore.ModeFile, nil, nil)); c != keystore.CodeBadRequest {
		t.Fatalf("no current passphrase: %q", c)
	}
	if got := len(k.wrong); got != 1 {
		t.Fatalf("wrong attempts = %d, want 1", got)
	}
	if st := k.Status(); st.Mode != keystore.ModePassphrase {
		t.Fatalf("mode changed by a refused call: %s", st.Mode)
	}

	// Passphrase to a key file.
	if err := k.ChangeProtection(keystore.ModeFile, nil, []byte(testPass)); err != nil {
		t.Fatal(err)
	}
	if st := k.Status(); st.Mode != keystore.ModeFile || st.State != keystore.StateUnsealed {
		t.Fatalf("after: %+v", st)
	}
	if !opens(t, k, rec) {
		t.Fatal("the keystore no longer opens what it wrapped")
	}
	// The same protection again is nothing to do.
	if c := code(t, k.ChangeProtection(keystore.ModeFile, nil, nil)); c != keystore.CodeRefused {
		t.Fatalf("same mode: %q", c)
	}
	k.Close()
	k = reopen(t, dir) // a file keystore opens by itself
	if st := k.Status(); st.Mode != keystore.ModeFile || st.State != keystore.StateUnsealed {
		t.Fatalf("restart: %+v", st)
	}
	if !opens(t, k, rec) {
		t.Fatal("after a restart the keystore does not open what it wrapped")
	}

	// File to a new passphrase, then to another one.
	if err := k.ChangeProtection(keystore.ModePassphrase, []byte(newPass), nil); err != nil {
		t.Fatal(err)
	}
	if c := code(t, k.ChangeProtection(keystore.ModePassphrase, []byte("short"), []byte(newPass))); c != keystore.CodeBadRequest {
		t.Fatalf("short passphrase: %q", c)
	}
	k.Close()
	k = reopen(t, dir)
	if st := k.Status(); st.State != keystore.StateSealed {
		t.Fatalf("a passphrase keystore should wait after a restart: %+v", st)
	}
	if c := code(t, k.Unseal([]byte(testPass))); c != keystore.CodeDenied {
		t.Fatalf("the old passphrase still opens it: %q", c)
	}
	if err := k.Unseal([]byte(newPass)); err != nil {
		t.Fatal(err)
	}
	if !opens(t, k, rec) {
		t.Fatal("the new passphrase does not open what the keystore wrapped")
	}
	if err := k.ChangeProtection(keystore.ModePassphrase, []byte(testPass), []byte(newPass)); err != nil {
		t.Fatalf("passphrase to a new passphrase: %v", err)
	}
	k.Close()
	k = reopen(t, dir)
	if err := k.Unseal([]byte(testPass)); err != nil {
		t.Fatal(err)
	}
	if !opens(t, k, rec) {
		t.Fatal("not open after the second new passphrase")
	}

	// Every generation but the current one is gone, and the state names no key.
	var sealed []string
	for _, f := range files(t, dir) {
		if m := sealedName.MatchString(f); m {
			sealed = append(sealed, f)
		}
	}
	if len(sealed) != 2 {
		t.Fatalf("sealed files = %v, want one per version", sealed)
	}

	// The recovery file made before all this still restores it on a new host.
	file, err := k.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	other := finishedRestore(t, file, rc)
	if !opens(t, other, rec) {
		t.Fatal("the restored keystore does not open what the original wrapped")
	}
}

func finishedRestore(t *testing.T, file, rc []byte) *Keystore {
	t.Helper()
	k := openPlain(t, t.TempDir(), nil)
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, file); err != nil {
		t.Fatal(err)
	}
	return k
}

// TestChangeProtectionNeedsAnOpenKeystore: a sealed keystore, one that is
// not set up, and an unknown mode are refused, and nothing is written.
func TestChangeProtectionNeedsAnOpenKeystore(t *testing.T) {
	k := openPlain(t, t.TempDir(), nil)
	if c := code(t, k.ChangeProtection(keystore.ModeFile, nil, nil)); c != keystore.CodeUninitialised {
		t.Fatalf("not set up: %q", c)
	}
	dir := t.TempDir()
	k, _ = finished(t, dir, keystore.ModePassphrase)
	if c := code(t, k.ChangeProtection("plain", nil, []byte(testPass))); c != keystore.CodeBadRequest {
		t.Fatalf("unknown mode: %q", c)
	}
	if c := code(t, k.ChangeProtection(keystore.ModeTPM, nil, []byte(testPass))); c != keystore.CodeRefused {
		t.Fatalf("no TPM: %q", c) // the keystore sees none
	}
	k.Close()
	k = reopen(t, dir)
	before := files(t, dir)
	if c := code(t, k.ChangeProtection(keystore.ModeFile, nil, []byte(testPass))); c != keystore.CodeSealed {
		t.Fatalf("sealed: %q", c)
	}
	if got := files(t, dir); len(got) != len(before) {
		t.Fatalf("a refused change wrote files: %v -> %v", before, got)
	}
}

// TestChangeProtectionLeavesNoHalfState: files of a change that never
// committed, and the old files of one that did, are removed when the
// keystore opens, and the state's own files are never touched.
func TestChangeProtectionLeavesNoHalfState(t *testing.T) {
	dir := t.TempDir()
	k, _ := finished(t, dir, keystore.ModeFile)
	rec := escrowUnder(t, k, "key1")
	k.Close()
	// A change that ended before its commit: a next generation nothing names.
	orphan := filepath.Join(dir, "kek-v1.sealed.g1")
	if err := os.WriteFile(orphan, []byte("junk"), 0o600); err != nil {
		t.Fatal(err)
	}
	k = reopen(t, dir)
	if _, err := os.Stat(orphan); !os.IsNotExist(err) {
		t.Fatalf("the orphan was not removed: %v", err)
	}
	if !opens(t, k, rec) {
		t.Fatal("the keystore does not open after the clean-up")
	}
	// A committed change leaves the old generation: gone at the next start.
	if err := k.ChangeProtection(keystore.ModePassphrase, []byte(testPass), nil); err != nil {
		t.Fatal(err)
	}
	old := filepath.Join(dir, "kek-v1.sealed")
	if err := os.WriteFile(old, []byte("old"), 0o600); err != nil { // as if its removal failed
		t.Fatal(err)
	}
	k.Close()
	k = reopen(t, dir)
	if _, err := os.Stat(old); !os.IsNotExist(err) {
		t.Fatalf("the old generation was not removed: %v", err)
	}
	if err := k.Unseal([]byte(testPass)); err != nil {
		t.Fatal(err)
	}
	if !opens(t, k, rec) {
		t.Fatal("not open")
	}
}

// TestRestoreOverAChangedKeystore: a keystore whose protection was changed
// (so its sealed keys are in a later generation) is restored over, by the
// code, and opens again.
func TestRestoreOverAChangedKeystore(t *testing.T) {
	dir := t.TempDir()
	k, rc := finished(t, dir, keystore.ModePassphrase)
	rec := escrowUnder(t, k, "key1")
	if err := k.ChangeProtection(keystore.ModePassphrase, []byte(newPass), []byte(testPass)); err != nil {
		t.Fatal(err)
	}
	k.Close()
	k = reopen(t, dir) // sealed: the new passphrase is lost
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, nil); err != nil {
		t.Fatal(err)
	}
	if !opens(t, k, rec) {
		t.Fatal("the restored keystore does not open what it wrapped")
	}
	k.Close()
	k = reopen(t, dir)
	if st := k.Status(); st.State != keystore.StateUnsealed {
		t.Fatalf("restart after restore: %+v", st)
	}
}

// badProtector seals what it cannot open again, as a failing TPM could.
type badProtector struct {
	fileProtector
	unseal func() ([]byte, error)
}

func (p badProtector) Unseal(int, []byte) ([]byte, error) { return p.unseal() }

// TestProveSealed: a change of protection commits only a sealed key that the
// new protector opens to the very key held.
func TestProveSealed(t *testing.T) {
	want := bytes.Repeat([]byte{7}, KEKSize)
	path := filepath.Join(t.TempDir(), "kek-v1.sealed.g1")
	if err := os.WriteFile(path, want, 0o600); err != nil {
		t.Fatal(err)
	}
	if err := proveSealed(fileProtector{}, 1, path, want); err != nil {
		t.Fatalf("a sound sealed key: %v", err)
	}
	for name, unseal := range map[string]func() ([]byte, error){
		"refuses":           func() ([]byte, error) { return nil, ErrTPMPolicy },
		"opens another key": func() ([]byte, error) { return bytes.Repeat([]byte{8}, KEKSize), nil },
	} {
		if err := proveSealed(badProtector{unseal: unseal}, 1, path, want); err == nil {
			t.Errorf("a protector that %s was accepted", name)
		}
	}
	if err := proveSealed(fileProtector{}, 1, path+".missing", want); err == nil {
		t.Error("a file that is not there was accepted")
	}
}
