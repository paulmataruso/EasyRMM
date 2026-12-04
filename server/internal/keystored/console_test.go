package keystored

import (
	"bytes"
	"context"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// openPlain opens a keystore as a host with no TPM and no mode set has it.
func openPlain(t *testing.T, dir string, now func() time.Time) *Keystore {
	t.Helper()
	k, err := Open(Options{Dir: dir, HasTPM: func() bool { return false }, Now: now})
	if err != nil {
		t.Fatal(err)
	}
	t.Cleanup(k.Close)
	return k
}

// TestConsoleSetUpChoosesTheMode: the console names the protection, and the
// stand-in file mode needs no setting at the host when it is asked for by name.
func TestConsoleSetUpChoosesTheMode(t *testing.T) {
	t.Run("passphrase", func(t *testing.T) {
		k := openPlain(t, t.TempDir(), nil)
		rc, err := k.InitFromConsole(keystore.ModePassphrase, []byte(testPass))
		if err != nil || len(rc) == 0 {
			t.Fatalf("init: %v", err)
		}
		if st := k.Status(); st.State != keystore.StateUnsealed || st.Mode != keystore.ModePassphrase || st.Primary != 0 || st.RecoveryVerified {
			t.Fatalf("status after init: %+v", st)
		}
		if v, err := k.VerifyRecoveryOf(1, rc); err != nil || v != 1 {
			t.Fatalf("verify: %d %v", v, err)
		}
		if st := k.Status(); st.Primary != 1 || !st.RecoveryVerified {
			t.Errorf("status after verify: %+v", st)
		}
	})
	t.Run("file, by name", func(t *testing.T) {
		dir := t.TempDir()
		k := openPlain(t, dir, nil)
		rc, err := k.InitFromConsole(keystore.ModeFile, nil)
		if err != nil {
			t.Fatalf("init: %v", err)
		}
		if _, err := k.VerifyRecoveryOf(1, rc); err != nil {
			t.Fatal(err)
		}
		k.Close()
		// It opens by itself at the next start, with no setting at the host.
		again := openPlain(t, dir, nil)
		if st := again.Status(); st.State != keystore.StateUnsealed || st.Mode != keystore.ModeFile || st.Primary != 1 {
			t.Errorf("status after a restart: %+v", st)
		}
	})
	t.Run("the host's init still needs the setting for file mode", func(t *testing.T) {
		k := openPlain(t, t.TempDir(), nil)
		if _, _, err := k.Init(keystore.ModeFile, nil); code(t, err) != keystore.CodeRefused {
			t.Errorf("file mode at the host without the setting: %v", err)
		}
	})
	t.Run("tpm without a TPM", func(t *testing.T) {
		k := openPlain(t, t.TempDir(), nil)
		if _, err := k.InitFromConsole(keystore.ModeTPM, nil); code(t, err) != keystore.CodeRefused {
			t.Errorf("TPM mode without a TPM: %v", err)
		}
		if st := k.Status(); st.State != keystore.StateUninitialised || st.TPMAvailable {
			t.Errorf("status: %+v", st)
		}
	})
	t.Run("no mode named", func(t *testing.T) {
		k := openPlain(t, t.TempDir(), nil)
		for _, mode := range []string{"", "auto", "../file"} {
			if _, err := k.InitFromConsole(mode, []byte(testPass)); code(t, err) != keystore.CodeBadRequest {
				t.Errorf("mode %q: %v", mode, err)
			}
		}
	})
	t.Run("a short passphrase", func(t *testing.T) {
		k := openPlain(t, t.TempDir(), nil)
		if _, err := k.InitFromConsole(keystore.ModePassphrase, []byte("too short")); code(t, err) != keystore.CodeBadRequest {
			t.Errorf("short passphrase: %v", err)
		}
	})
	t.Run("the status says a TPM is there", func(t *testing.T) {
		k, err := Open(Options{Dir: t.TempDir(), HasTPM: func() bool { return true }})
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(k.Close)
		if st := k.Status(); !st.TPMAvailable {
			t.Errorf("status: %+v", st)
		}
	})
}

// TestConsoleVerifiesByVersion: the console names a version, never a path.
func TestConsoleVerifiesByVersion(t *testing.T) {
	k := openPlain(t, t.TempDir(), nil)
	if _, err := k.VerifyRecoveryOf(1, []byte("x")); code(t, err) != keystore.CodeUninitialised {
		t.Errorf("before init: %v", err)
	}
	rc, err := k.InitFromConsole(keystore.ModePassphrase, []byte(testPass))
	if err != nil {
		t.Fatal(err)
	}
	for _, v := range []int{0, 2, -1} {
		if _, err := k.VerifyRecoveryOf(v, rc); code(t, err) != keystore.CodeBadRequest {
			t.Errorf("version %d: %v", v, err)
		}
	}
	other, err := NewRecoveryCode()
	if err != nil {
		t.Fatal(err)
	}
	if _, err := k.VerifyRecoveryOf(1, other); code(t, err) != keystore.CodeDenied {
		t.Errorf("another code: %v", err)
	}
	if st := k.Status(); st.Primary != 0 {
		t.Errorf("a wrong code verified the version: %+v", st)
	}
	if v, err := k.VerifyRecoveryOf(1, rc); err != nil || v != 1 {
		t.Errorf("the right code: %d %v", v, err)
	}
}

// TestConsoleWrongAttemptsAreCounted: after WrongAttempts wrong passphrases
// the keystore refuses the console another, the right one too, until the
// window has passed. The host's unseal is not counted.
func TestConsoleWrongAttemptsAreCounted(t *testing.T) {
	now := time.Date(2026, 11, 30, 12, 0, 0, 0, time.UTC)
	clock := func() time.Time { return now }
	dir := t.TempDir()
	k := openPlain(t, dir, clock)
	rc, err := k.InitFromConsole(keystore.ModePassphrase, []byte(testPass))
	if err != nil {
		t.Fatal(err)
	}
	if _, err := k.VerifyRecoveryOf(1, rc); err != nil {
		t.Fatal(err)
	}
	k.Close()

	k = openPlain(t, dir, clock)
	if st := k.Status(); st.State != keystore.StateSealed || st.Detail != "sealed: waiting for its passphrase" {
		t.Fatalf("after a restart: %+v", st)
	}
	for i := range WrongAttempts {
		if err := k.UnsealFromConsole([]byte("not the passphrase at all")); code(t, err) != keystore.CodeDenied {
			t.Fatalf("wrong passphrase %d: %v", i+1, err)
		}
		now = now.Add(time.Second)
	}
	if err := k.UnsealFromConsole([]byte(testPass)); code(t, err) != keystore.CodeLimit {
		t.Fatalf("the right passphrase after %d wrong ones: %v", WrongAttempts, err)
	}
	if _, err := k.VerifyRecoveryOf(1, rc); code(t, err) != keystore.CodeLimit {
		t.Errorf("a recovery code while the console is held back: %v", err)
	}
	if st := k.Status(); st.State != keystore.StateSealed {
		t.Fatalf("still sealed: %+v", st)
	}
	now = now.Add(WrongWindow)
	if err := k.UnsealFromConsole([]byte(testPass)); err != nil {
		t.Fatalf("after the window: %v", err)
	}
	if st := k.Status(); st.State != keystore.StateUnsealed {
		t.Errorf("status: %+v", st)
	}

	// The person at the host is never held back.
	k.Close()
	k = openPlain(t, dir, clock)
	for range WrongAttempts {
		_ = k.UnsealFromConsole([]byte("not the passphrase at all"))
	}
	if err := k.Unseal([]byte(testPass)); err != nil {
		t.Errorf("the host's unseal after the console's wrong ones: %v", err)
	}
}

// TestBundleForDownload: a version's bundle is the file the keystore wrote.
func TestBundleForDownload(t *testing.T) {
	dir := t.TempDir()
	k := openPlain(t, dir, nil)
	if _, err := k.Bundle(1); code(t, err) != keystore.CodeUninitialised {
		t.Errorf("before init: %v", err)
	}
	if _, err := k.InitFromConsole(keystore.ModeFile, nil); err != nil {
		t.Fatal(err)
	}
	onDisk, err := os.ReadFile(bundlePath(dir, 1))
	if err != nil {
		t.Fatal(err)
	}
	got, err := k.Bundle(1)
	if err != nil || !bytes.Equal(got, onDisk) || !bytes.Contains(got, []byte(bundleFormat)) {
		t.Errorf("bundle: %v", err)
	}
	if _, err := k.Bundle(2); code(t, err) != keystore.CodeBadRequest {
		t.Errorf("a version it does not have: %v", err)
	}
	if err := os.Remove(bundlePath(dir, 1)); err != nil {
		t.Fatal(err)
	}
	if _, err := k.Bundle(1); code(t, err) != keystore.CodeVersionLost {
		t.Errorf("a bundle that is gone: %v", err)
	}
}

// TestStartOver: a keystore whose recovery was never proved can be made
// uninitialised again; one whose recovery was proved cannot, ever.
func TestStartOver(t *testing.T) {
	dir := t.TempDir()
	k := openPlain(t, dir, nil)
	if err := k.Reset(); code(t, err) != keystore.CodeUninitialised {
		t.Errorf("before init: %v", err)
	}
	first, err := k.InitFromConsole(keystore.ModePassphrase, []byte(testPass))
	if err != nil {
		t.Fatal(err)
	}
	if err := k.Reset(); err != nil {
		t.Fatalf("start over before the recovery was proved: %v", err)
	}
	if st := k.Status(); st.State != keystore.StateUninitialised || len(st.Versions) != 0 {
		t.Fatalf("status: %+v", st)
	}
	for _, name := range []string{filepath.Join(dir, stateFileName), k.blobPath(1), bundlePath(dir, 1)} {
		if _, err := os.Stat(name); !errors.Is(err, os.ErrNotExist) {
			t.Errorf("%s was left: %v", filepath.Base(name), err)
		}
	}
	// A new setup is a new keystore: the first code opens nothing of it.
	second, err := k.InitFromConsole(keystore.ModeFile, nil)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := k.VerifyRecoveryOf(1, first); code(t, err) != keystore.CodeDenied {
		t.Errorf("the first keystore's code on the second: %v", err)
	}
	if _, err := k.VerifyRecoveryOf(1, second); err != nil {
		t.Fatal(err)
	}
	// Proved, it may wrap keys: it is never started over.
	if err := k.Reset(); code(t, err) != keystore.CodeRefused {
		t.Fatalf("start over after the recovery was proved: %v", err)
	}
	if _, _, _, err := k.CreateOrgKey("org1", "key1", "escrow"); err != nil {
		t.Errorf("the keystore was harmed by the refused start-over: %v", err)
	}
	// A pending newer version does not make an old keystore new.
	if _, _, err := k.NewVersion(); err != nil {
		t.Fatal(err)
	}
	if err := k.Reset(); code(t, err) != keystore.CodeRefused {
		t.Errorf("start over with a pending second version: %v", err)
	}
	k.Close()
	if st := openPlain(t, dir, nil).Status(); st.Primary != 1 || len(st.Versions) != 2 {
		t.Errorf("after a restart: %+v", st)
	}
}

// TestFinishWithoutTypingTheCode: the keystore opens a new bundle with its
// code itself at init, so a setup is finished on the operator's word once the
// bundle was downloaded, with no code typed back. Not before the download,
// and not for a keystore made before it checked its own bundle.
func TestFinishWithoutTypingTheCode(t *testing.T) {
	version := func(t *testing.T, k *Keystore, n int) keystore.KEKVersion {
		t.Helper()
		for _, v := range k.Status().Versions {
			if v.Version == n {
				return v
			}
		}
		t.Fatalf("no version %d", n)
		return keystore.KEKVersion{}
	}

	t.Run("a new keystore", func(t *testing.T) {
		dir := t.TempDir()
		k := openPlain(t, dir, nil)
		if _, err := k.ConfirmRecovery(1); code(t, err) != keystore.CodeUninitialised {
			t.Errorf("before init: %v", err)
		}
		rc, err := k.InitFromConsole(keystore.ModeFile, nil)
		if err != nil {
			t.Fatal(err)
		}
		if v := version(t, k, 1); !v.CanConfirm || v.BundleTakenAt != nil || v.State != "pending" || v.Proof != "" {
			t.Fatalf("after init: %+v", v)
		}
		// The bundle has to have left the keystore first.
		if _, err := k.ConfirmRecovery(1); code(t, err) != keystore.CodeRefused {
			t.Fatalf("finished before the bundle was downloaded: %v", err)
		}
		if _, err := k.ConfirmRecovery(2); code(t, err) != keystore.CodeBadRequest {
			t.Errorf("a version it does not have: %v", err)
		}
		if st := k.Status(); st.Primary != 0 || st.RecoveryVerified {
			t.Fatalf("a refused finish changed the keystore: %+v", st)
		}
		if _, _, _, err := k.CreateOrgKey("org1", "key1", "escrow"); code(t, err) != keystore.CodeNotVerified {
			t.Errorf("a key was wrapped before the setup was finished: %v", err)
		}
		if _, err := k.Bundle(1); err != nil {
			t.Fatal(err)
		}
		taken := version(t, k, 1).BundleTakenAt
		if taken == nil {
			t.Fatal("the download was not recorded")
		}
		if v, err := k.ConfirmRecovery(1); err != nil || v != 1 {
			t.Fatalf("finish: %d %v", v, err)
		}
		st := k.Status()
		if v := version(t, k, 1); st.Primary != 1 || !st.RecoveryVerified || v.State != "active" || v.Proof != keystore.ProofSelfCheck || v.CanConfirm || v.RecoveryVerifiedAt == nil {
			t.Fatalf("after the finish: %+v %+v", st, v)
		}
		// Again changes nothing, and it wraps now and is never started over.
		at := version(t, k, 1).RecoveryVerifiedAt
		if v, err := k.ConfirmRecovery(1); err != nil || v != 1 || !version(t, k, 1).RecoveryVerifiedAt.Equal(*at) {
			t.Errorf("finishing twice: %d %v", v, err)
		}
		if _, _, _, err := k.CreateOrgKey("org1", "key1", "escrow"); err != nil {
			t.Errorf("no key is wrapped after the finish: %v", err)
		}
		if err := k.Reset(); code(t, err) != keystore.CodeRefused {
			t.Errorf("start over after the finish: %v", err)
		}
		// A second download does not move the first one's time.
		if _, err := k.Bundle(1); err != nil || !version(t, k, 1).BundleTakenAt.Equal(*taken) {
			t.Errorf("the download's time moved: %v", err)
		}
		// The code can be checked at any time, and that is then on record.
		if _, err := k.VerifyRecoveryOf(1, rc); err != nil {
			t.Fatal(err)
		}
		if v := version(t, k, 1); v.Proof != keystore.ProofCode {
			t.Errorf("after the code was typed: %+v", v)
		}

		// A later version: its bundle is sealed to the same recovery key, so the
		// same rule holds, download first.
		if _, _, err := k.NewVersion(); err != nil {
			t.Fatal(err)
		}
		if v := version(t, k, 2); !v.CanConfirm || v.State != "pending" {
			t.Fatalf("the new version: %+v", v)
		}
		if _, err := k.ConfirmRecovery(2); code(t, err) != keystore.CodeRefused {
			t.Errorf("the new version put to use before its bundle was downloaded: %v", err)
		}
		if _, err := k.Bundle(2); err != nil {
			t.Fatal(err)
		}
		if _, err := k.ConfirmRecovery(2); err != nil {
			t.Fatal(err)
		}
		if st := k.Status(); st.Primary != 2 {
			t.Errorf("the new version is not primary: %+v", st)
		}
		// It is all in the state file: a restart finds it.
		k.Close()
		again := openPlain(t, dir, nil)
		if st, v := again.Status(), version(t, again, 2); st.Primary != 2 || v.Proof != keystore.ProofSelfCheck || v.BundleTakenAt == nil {
			t.Errorf("after a restart: %+v %+v", st, v)
		}
	})

	t.Run("a keystore made before it checked its own bundle", func(t *testing.T) {
		k := openPlain(t, t.TempDir(), nil)
		rc, err := k.InitFromConsole(keystore.ModeFile, nil)
		if err != nil {
			t.Fatal(err)
		}
		k.mu.Lock()
		k.st.Versions[0].SelfChecked = false // as 1.0.0-rc.6 wrote it
		k.mu.Unlock()
		if v := version(t, k, 1); v.CanConfirm {
			t.Fatalf("it says it can be finished without the code: %+v", v)
		}
		if _, err := k.Bundle(1); err != nil {
			t.Fatal(err)
		}
		if _, err := k.ConfirmRecovery(1); code(t, err) != keystore.CodeNotVerified {
			t.Fatalf("finished without anyone having opened its bundle: %v", err)
		}
		if st := k.Status(); st.Primary != 0 {
			t.Fatalf("status: %+v", st)
		}
		// The code typed back finishes it, as before.
		if _, err := k.VerifyRecoveryOf(1, rc); err != nil {
			t.Fatal(err)
		}
		if v := version(t, k, 1); k.Status().Primary != 1 || v.Proof != keystore.ProofCode {
			t.Errorf("after the code: %+v", v)
		}
	})

	t.Run("the host's init checks its bundle too", func(t *testing.T) {
		k := openPass(t, t.TempDir())
		if _, _, err := k.Init(keystore.ModePassphrase, []byte(testPass)); err != nil {
			t.Fatal(err)
		}
		if v := version(t, k, 1); !v.CanConfirm {
			t.Errorf("after the host's init: %+v", v)
		}
	})
}

// TestConsoleOperationsOnTheSockets: the service socket takes the console's
// operations when console setup is on and refuses each when it is off; the
// admin socket never takes them, and the console's verify takes no path.
func TestConsoleOperationsOnTheSockets(t *testing.T) {
	serve := func(t *testing.T, consoleSetup bool) (sc, ac *keystore.Client, stateDir string) {
		t.Helper()
		stateDir = t.TempDir()
		k := openPlain(t, stateDir, nil)
		dir, err := os.MkdirTemp("", "ks")
		if err != nil {
			t.Fatal(err)
		}
		t.Cleanup(func() { _ = os.RemoveAll(dir) })
		svc, err := Listen(filepath.Join(dir, "s.sock"), 0o660)
		if err != nil {
			t.Fatal(err)
		}
		adm, err := Listen(filepath.Join(dir, "a.sock"), 0o600)
		if err != nil {
			t.Fatal(err)
		}
		uid := uint32(os.Getuid()) //nolint:gosec // a uid
		srv := &Server{KS: k, ServiceUIDs: []uint32{uid}, AdminUID: uid, ConsoleSetup: consoleSetup, ReadTimeout: 5 * time.Second}
		ctx, cancel := context.WithCancel(context.Background())
		done := make(chan struct{})
		go func() { _ = srv.Serve(ctx, svc, adm); close(done) }()
		t.Cleanup(func() { cancel(); <-done })
		return &keystore.Client{Path: filepath.Join(dir, "s.sock"), Timeout: 30 * time.Second},
			&keystore.Client{Path: filepath.Join(dir, "a.sock"), Timeout: 30 * time.Second}, stateDir
	}
	remote := func(err error) string {
		var re *keystore.RemoteError
		if errors.As(err, &re) {
			return re.Code
		}
		if err != nil {
			return "other:" + err.Error()
		}
		return ""
	}
	webOps := []string{keystore.OpWebInit, keystore.OpWebUnseal, keystore.OpWebVerifyRecovery, keystore.OpWebBundle, keystore.OpWebReset, keystore.OpWebNewVersion, keystore.OpWebConfirm,
		keystore.OpWebRecoveryFile, keystore.OpWebRestore, keystore.OpWebRestoreLost}
	ctx := context.Background()

	t.Run("on", func(t *testing.T) {
		sc, ac, stateDir := serve(t, true)
		st, err := sc.Status(ctx)
		if err != nil || !st.ConsoleSetup || st.State != keystore.StateUninitialised {
			t.Fatalf("status: %+v %v", st, err)
		}
		for _, op := range webOps {
			if _, err := ac.Do(ctx, keystore.Request{Op: op, Mode: keystore.ModeFile, Version: 1}); remote(err) != keystore.CodeBadRequest {
				t.Errorf("%s on the admin socket: %v", op, err)
			}
		}
		r, err := sc.Do(ctx, keystore.Request{Op: keystore.OpWebInit, Mode: keystore.ModePassphrase, Passphrase: []byte(testPass)})
		if err != nil || r.RecoveryCode == "" || r.BundlePath != "" {
			t.Fatalf("init: %+v %v", r, err)
		}
		rc := r.RecoveryCode
		b, err := sc.Do(ctx, keystore.Request{Op: keystore.OpWebBundle, Version: 1})
		if err != nil || !bytes.Contains(b.Bundle, []byte(bundleFormat)) {
			t.Fatalf("bundle: %v", err)
		}
		// A path is not taken: the bundle is the version's, whatever is sent.
		decoy := filepath.Join(t.TempDir(), "decoy.bundle")
		if err := os.WriteFile(decoy, []byte("{}"), 0o600); err != nil {
			t.Fatal(err)
		}
		if r, err := sc.Do(ctx, keystore.Request{Op: keystore.OpWebVerifyRecovery, Bundle: decoy, Version: 1, Code: []byte(rc)}); err != nil || r.Version != 1 {
			t.Fatalf("verify by version with a path sent too: %+v %v", r, err)
		}
		if _, err := sc.Do(ctx, keystore.Request{Op: keystore.OpWebVerifyRecovery, Bundle: bundlePath(stateDir, 1), Code: []byte(rc)}); remote(err) != keystore.CodeBadRequest {
			t.Errorf("verify by a path alone: %v", err)
		}
		if r, err := sc.Do(ctx, keystore.Request{Op: keystore.OpWebNewVersion}); err != nil || r.Version != 2 {
			t.Errorf("new version: %+v %v", r, err)
		}
		if _, err := sc.Do(ctx, keystore.Request{Op: keystore.OpWebReset}); remote(err) != keystore.CodeRefused {
			t.Errorf("start over of a keystore that was proved: %v", err)
		}
		if _, err := sc.Do(ctx, keystore.Request{Op: keystore.OpWebUnseal, Passphrase: []byte(testPass)}); remote(err) != keystore.CodeRefused {
			t.Errorf("unseal of an open keystore: %v", err)
		}
	})

	t.Run("off", func(t *testing.T) {
		sc, _, _ := serve(t, false)
		st, err := sc.Status(ctx)
		if err != nil || st.ConsoleSetup {
			t.Fatalf("status: %+v %v", st, err)
		}
		for _, op := range webOps {
			if _, err := sc.Do(ctx, keystore.Request{Op: op, Mode: keystore.ModeFile, Passphrase: []byte(testPass), Version: 1}); remote(err) != keystore.CodeConsoleOff {
				t.Errorf("%s with console setup off: %v", op, err)
			}
		}
		if st, _ := sc.Status(ctx); st.State != keystore.StateUninitialised {
			t.Errorf("a refused operation changed the keystore: %+v", st)
		}
	})
}
