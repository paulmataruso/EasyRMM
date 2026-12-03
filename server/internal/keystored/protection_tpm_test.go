//go:build cgo

package keystored

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// TestChangeProtectionToAndFromTPM: a passphrase keystore moves to the TPM and
// opens by itself after a restart, then moves back to a passphrase. One test,
// since the software TPM is one instance.
func TestChangeProtectionToAndFromTPM(t *testing.T) {
	dir := t.TempDir()
	open, stop := startSim(t, 7)
	defer stop()
	k, err := Open(Options{Dir: dir, Mode: keystore.ModePassphrase, OpenTPM: open, HasTPM: func() bool { return true }})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(k.Close)
	if _, err := k.InitFromConsole(keystore.ModePassphrase, []byte(testPass)); err != nil {
		t.Fatal(err)
	}
	if _, err := k.Bundle(1); err != nil {
		t.Fatal(err)
	}
	if _, err := k.ConfirmRecovery(1); err != nil {
		t.Fatal(err)
	}
	rec := escrowUnder(t, k, "key1")
	if err := k.ChangeProtection(keystore.ModeTPM, nil, []byte(testPass)); err != nil {
		t.Fatal(err)
	}
	k.Close()
	k = openTPMKeystore(t, dir, open)
	if st := k.Status(); st.Mode != keystore.ModeTPM || st.State != keystore.StateUnsealed {
		t.Fatalf("restart: %+v", st)
	}
	if !opens(t, k, rec) {
		t.Fatal("the TPM keystore does not open what it wrapped")
	}
	if err := k.ChangeProtection(keystore.ModePassphrase, []byte(newPass), nil); err != nil {
		t.Fatal(err)
	}
	if !opens(t, k, rec) {
		t.Fatal("not open after moving off the TPM")
	}
}
