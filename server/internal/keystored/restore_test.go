package keystored

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// sealedRecord is an escrow record sealed to an organization's key, and what
// the keystore needs to check it.
type sealedRecord struct {
	wrapped string
	ctx     escrowcrypto.Context
	enc, ct []byte
	fp      []byte
}

// escrowUnder makes an organization key in k and seals a record to it.
func escrowUnder(t *testing.T, k *Keystore, keyID string) sealedRecord {
	t.Helper()
	pub, wrapped, _, err := k.CreateOrgKey("org1", keyID, "escrow")
	if err != nil {
		t.Fatal(err)
	}
	c := ctxOf("org1", "dev1", "vol1", "prot1", keyID)
	enc, ct, err := escrowcrypto.Seal(pub, c, []byte(blPassword))
	if err != nil {
		t.Fatal(err)
	}
	fp := escrowcrypto.Fingerprint("prot1", []byte(blPassword))
	return sealedRecord{wrapped: wrapped, ctx: c, enc: enc, ct: ct, fp: fp[:]}
}

// opens says whether k opens the record: only a keystore that holds the KEK
// that wrapped the organization's key can.
func opens(t *testing.T, k *Keystore, r sealedRecord) bool {
	t.Helper()
	res, err := k.VerifyEscrow(r.wrapped, r.ctx, r.enc, r.ct, r.fp, "bitlocker")
	return err == nil && res == keystore.Match
}

// finished is a keystore set up from the console and finished, with its code.
func finished(t *testing.T, dir, mode string) (*Keystore, []byte) {
	t.Helper()
	k := openPlain(t, dir, nil)
	var pass []byte
	if mode == keystore.ModePassphrase {
		pass = []byte(testPass)
	}
	rc, err := k.InitFromConsole(mode, pass)
	if err != nil {
		t.Fatal(err)
	}
	if _, err := k.Bundle(1); err != nil {
		t.Fatal(err)
	}
	if _, err := k.ConfirmRecovery(1); err != nil {
		t.Fatal(err)
	}
	return k, rc
}

func files(t *testing.T, dir string) []string {
	t.Helper()
	var out []string
	err := filepath.WalkDir(dir, func(p string, d os.DirEntry, err error) error {
		if err == nil && !d.IsDir() && filepath.Base(p) != "journal.log" {
			rel, _ := filepath.Rel(dir, p)
			out = append(out, rel)
		}
		return err
	})
	if err != nil {
		t.Fatal(err)
	}
	return out
}

// TestRestoreOnANewHost: the host is lost with its keystore. The recovery
// file and the code give every KEK version back on another host, under
// another protection, and the organization keys the old keystore wrapped
// open there. Without the code, with another code or with a damaged file,
// nothing is restored and nothing is left behind.
func TestRestoreOnANewHost(t *testing.T) {
	old, rc := finished(t, t.TempDir(), keystore.ModePassphrase)
	first := escrowUnder(t, old, "key1")
	if _, _, err := old.NewVersion(); err != nil {
		t.Fatal(err)
	}
	if _, err := old.Bundle(2); err != nil {
		t.Fatal(err)
	}
	if _, err := old.ConfirmRecovery(2); err != nil {
		t.Fatal(err)
	}
	second := escrowUnder(t, old, "key2") // wrapped by version 2
	file, err := old.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	if bytes.Contains(file, rc) {
		t.Fatal("the keystore put the recovery code in the recovery file")
	}
	var doc struct {
		Format       string            `json:"format"`
		RecoverySalt []byte            `json:"recoverySalt"`
		Bundles      []json.RawMessage `json:"bundles"`
	}
	if err := json.Unmarshal(file, &doc); err != nil || doc.Format != recoveryFileFormat || len(doc.RecoverySalt) != saltSize || len(doc.Bundles) != 2 {
		t.Fatalf("recovery file: %+v %v", doc, err)
	}
	old.Close()

	dir := t.TempDir()
	fresh := openPlain(t, dir, nil)
	before := files(t, dir)
	other, err := NewRecoveryCode()
	if err != nil {
		t.Fatal(err)
	}
	for name, tc := range map[string]struct {
		code, file []byte
		want       string
	}{
		"no file":       {rc, nil, keystore.CodeBadRequest},
		"no code":       {nil, file, keystore.CodeBadRequest},
		"another code":  {other, file, keystore.CodeDenied},
		"not a file":    {rc, []byte("recovery"), keystore.CodeBadRequest},
		"another kind":  {rc, []byte(`{"format":"something-else"}`), keystore.CodeBadRequest},
		"no bundles":    {rc, []byte(`{"format":"` + recoveryFileFormat + `","recoverySalt":"AAAAAAAAAAAAAAAAAAAAAA==","bundles":[]}`), keystore.CodeBadRequest},
		"a damaged one": {rc, bytes.Replace(file, []byte(`"ciphertext": "`), []byte(`"ciphertext": "AAAA`), 1), keystore.CodeDenied},
	} {
		if err := fresh.RestoreFromConsole(keystore.ModeFile, nil, tc.code, tc.file); code(t, err) != tc.want {
			t.Errorf("%s: %v, want %s", name, err, tc.want)
		}
	}
	if err := fresh.RestoreFromConsole("", nil, rc, file); code(t, err) != keystore.CodeBadRequest {
		t.Errorf("no protection named: %v", err)
	}
	if err := fresh.RestoreFromConsole(keystore.ModePassphrase, []byte("too short"), rc, file); code(t, err) != keystore.CodeBadRequest {
		t.Errorf("a short passphrase: %v", err)
	}
	if err := fresh.RestoreFromConsole(keystore.ModeTPM, nil, rc, file); code(t, err) != keystore.CodeRefused {
		t.Errorf("TPM protection without a TPM: %v", err)
	}
	if st := fresh.Status(); st.State != keystore.StateUninitialised {
		t.Fatalf("a refused restore set the keystore up: %+v", st)
	}
	if after := files(t, dir); len(after) != len(before) {
		t.Fatalf("a refused restore left files: %v", after)
	}

	if err := fresh.RestoreFromConsole(keystore.ModeFile, nil, rc, file); err != nil {
		t.Fatalf("restore: %v", err)
	}
	st := fresh.Status()
	if st.State != keystore.StateUnsealed || st.Mode != keystore.ModeFile || st.Primary != 2 || !st.RecoveryVerified || len(st.Versions) != 2 {
		t.Fatalf("after the restore: %+v", st)
	}
	for _, v := range st.Versions {
		if v.State != "active" || !v.Open || v.Proof != keystore.ProofCode || v.RecoveryVerifiedAt == nil {
			t.Errorf("version %d after the restore: %+v", v.Version, v)
		}
	}
	// What the lost keystore wrapped opens here: the keys are the same keys.
	if !opens(t, fresh, first) || !opens(t, fresh, second) {
		t.Fatal("the restored keystore does not open what the lost one wrapped")
	}
	// It is a whole keystore: it wraps, makes the same recovery file, and
	// opens by itself after a restart.
	third := escrowUnder(t, fresh, "key3")
	again, err := fresh.RecoveryFile()
	if err != nil || !bytes.Equal(again, file) {
		t.Errorf("the restored keystore's recovery file differs: %v", err)
	}
	if err := fresh.RestoreFromConsole(keystore.ModeFile, nil, rc, file); code(t, err) != keystore.CodeRefused {
		t.Errorf("a restore over an open keystore: %v", err)
	}
	fresh.Close()
	restarted := openPlain(t, dir, nil)
	if st := restarted.Status(); st.State != keystore.StateUnsealed || st.Primary != 2 {
		t.Fatalf("after a restart: %+v", st)
	}
	if !opens(t, restarted, first) || !opens(t, restarted, second) || !opens(t, restarted, third) {
		t.Error("after a restart the restored keystore does not open its keys")
	}
}

// TestRestoreWhenThePassphraseIsLost: a keystore that is set up and cannot
// open gets a new protection from the recovery code alone, with its own
// bundles; its versions keep their records and its keys still open.
func TestRestoreWhenThePassphraseIsLost(t *testing.T) {
	dir := t.TempDir()
	k, rc := finished(t, dir, keystore.ModePassphrase)
	rec := escrowUnder(t, k, "key1")
	was := k.Status().Versions[0]
	// An open keystore is never restored over.
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, nil); code(t, err) != keystore.CodeRefused {
		t.Fatalf("a restore over an open keystore: %v", err)
	}
	k.Close()

	now := time.Date(2026, 11, 30, 12, 0, 0, 0, time.UTC)
	clock := func() time.Time { return now }
	k = openPlain(t, dir, clock)
	if st := k.Status(); st.State != keystore.StateSealed {
		t.Fatalf("after a restart: %+v", st)
	}
	// Another keystore's code and file are not this one's.
	stranger, strangerCode := finished(t, t.TempDir(), keystore.ModeFile)
	strangerFile, err := stranger.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, strangerCode, nil); code(t, err) != keystore.CodeDenied {
		t.Errorf("another keystore's code: %v", err)
	}
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, strangerFile); code(t, err) != keystore.CodeDenied {
		t.Errorf("another keystore's recovery file: %v", err)
	}
	if st := k.Status(); st.State != keystore.StateSealed || st.Mode != keystore.ModePassphrase {
		t.Fatalf("a refused restore changed the keystore: %+v", st)
	}

	const newPass = "another passphrase, long enough"
	if err := k.RestoreFromConsole(keystore.ModePassphrase, []byte(newPass), rc, nil); err != nil {
		t.Fatalf("restore with the code alone: %v", err)
	}
	st := k.Status()
	if st.State != keystore.StateUnsealed || st.Mode != keystore.ModePassphrase || st.Primary != 1 || len(st.Versions) != 1 {
		t.Fatalf("after the restore: %+v", st)
	}
	if v := st.Versions[0]; v.Proof != was.Proof || !v.RecoveryVerifiedAt.Equal(*was.RecoveryVerifiedAt) || !v.CreatedAt.Equal(was.CreatedAt) || v.CheckValue != was.CheckValue {
		t.Errorf("the version's record changed: %+v, was %+v", v, was)
	}
	if !opens(t, k, rec) {
		t.Fatal("the keystore does not open its keys after the restore")
	}
	// The new passphrase opens it after a restart; the lost one does not.
	k.Close()
	k = openPlain(t, dir, clock)
	if err := k.Unseal([]byte(testPass)); code(t, err) != keystore.CodeDenied {
		t.Errorf("the lost passphrase after the restore: %v", err)
	}
	if err := k.Unseal([]byte(newPass)); err != nil {
		t.Fatalf("the new passphrase: %v", err)
	}
	if !opens(t, k, rec) {
		t.Error("the keystore does not open its keys after a restart")
	}

	// Wrong codes from the console are counted, as wrong passphrases are.
	k.Close()
	k = openPlain(t, dir, clock)
	for range WrongAttempts {
		if err := k.RestoreFromConsole(keystore.ModeFile, nil, strangerCode, nil); code(t, err) != keystore.CodeDenied {
			t.Fatalf("a wrong code: %v", err)
		}
		now = now.Add(time.Second)
	}
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, nil); code(t, err) != keystore.CodeLimit {
		t.Errorf("the right code after %d wrong ones: %v", WrongAttempts, err)
	}
	// The person at the host is not held back.
	if err := k.Restore(keystore.ModePassphrase, []byte(newPass), rc, nil); err != nil {
		t.Errorf("the host's restore after the console's wrong codes: %v", err)
	}
}

// TestRestoreNeedsEveryVersion: a keystore that cannot open is restored only
// whole. A version whose bundle is gone from it comes from the recovery file.
func TestRestoreNeedsEveryVersion(t *testing.T) {
	dir := t.TempDir()
	k, rc := finished(t, dir, keystore.ModePassphrase)
	rec := escrowUnder(t, k, "key1")
	file, err := k.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	k.Close()
	if err := os.Remove(bundlePath(dir, 1)); err != nil {
		t.Fatal(err)
	}
	k = openPlain(t, dir, nil)
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, nil); code(t, err) != keystore.CodeVersionLost {
		t.Fatalf("restore without the lost version's bundle: %v", err)
	}
	if st := k.Status(); st.State != keystore.StateSealed {
		t.Fatalf("a refused restore changed the keystore: %+v", st)
	}
	// A file with a version this keystore does not have is not its file.
	var doc recoveryFile
	if err := json.Unmarshal(file, &doc); err != nil {
		t.Fatal(err)
	}
	extra := doc.Bundles[0]
	extra.Version = 2
	doc.Bundles = append(doc.Bundles, extra)
	withExtra, err := json.Marshal(doc)
	if err != nil {
		t.Fatal(err)
	}
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, withExtra); code(t, err) != keystore.CodeBadRequest {
		t.Errorf("a file with a version this keystore does not have: %v", err)
	}
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, file); err != nil {
		t.Fatalf("restore with the recovery file: %v", err)
	}
	if !opens(t, k, rec) {
		t.Error("the keystore does not open its keys")
	}
	if _, err := os.Stat(bundlePath(dir, 1)); err != nil {
		t.Errorf("the bundle was not put back: %v", err)
	}
}

// TestRestoreAnUnfinishedSetup: a setup that was never finished and cannot
// open is restored as unfinished; the code has opened its bundle, so it is
// finished afterwards with no code typed.
func TestRestoreAnUnfinishedSetup(t *testing.T) {
	dir := t.TempDir()
	k := openPlain(t, dir, nil)
	rc, err := k.InitFromConsole(keystore.ModePassphrase, []byte(testPass))
	if err != nil {
		t.Fatal(err)
	}
	k.mu.Lock()
	k.st.Versions[0].SelfChecked = false // as 1.0.0-rc.6 wrote it
	if err := saveState(dir, k.st); err != nil {
		t.Fatal(err)
	}
	k.mu.Unlock()
	k.Close()
	k = openPlain(t, dir, nil)
	if err := k.RestoreFromConsole(keystore.ModeFile, nil, rc, nil); err != nil {
		t.Fatal(err)
	}
	st := k.Status()
	if st.Primary != 0 || st.RecoveryVerified || st.Versions[0].State != "pending" || !st.Versions[0].CanConfirm {
		t.Fatalf("after the restore: %+v", st)
	}
	if _, err := k.Bundle(1); err != nil {
		t.Fatal(err)
	}
	if _, err := k.ConfirmRecovery(1); err != nil {
		t.Errorf("finishing the restored setup: %v", err)
	}
}

// TestBundlesCarryTheSalt: a bundle is enough with the code, on any host,
// because it carries the recovery salt. One written before bundles did gets
// the salt when it is downloaded, and without it restores only its own
// keystore.
func TestBundlesCarryTheSalt(t *testing.T) {
	dir := t.TempDir()
	k, rc := finished(t, dir, keystore.ModeFile)
	rec := escrowUnder(t, k, "key1")
	salt := func(b []byte) []byte {
		bd, err := parseBundle(b)
		if err != nil {
			t.Fatal(err)
		}
		return bd.RecoverySalt
	}
	onDisk, err := os.ReadFile(bundlePath(dir, 1))
	if err != nil {
		t.Fatal(err)
	}
	k.mu.Lock()
	want := k.st.RecoverySalt
	k.mu.Unlock()
	if !bytes.Equal(salt(onDisk), want) || len(want) != saltSize {
		t.Fatal("a new bundle does not carry the recovery salt")
	}
	// As 1.0.0-rc.7 and earlier wrote it: no salt in the file.
	bd, _ := parseBundle(onDisk)
	bd.RecoverySalt = nil
	bare, err := json.MarshalIndent(bd, "", "  ")
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(bundlePath(dir, 1), bare, 0o600); err != nil {
		t.Fatal(err)
	}
	got, err := k.Bundle(1)
	if err != nil || !bytes.Equal(salt(got), want) {
		t.Fatalf("a downloaded bundle lacks the salt: %v", err)
	}
	file, err := k.RecoveryFile()
	if err != nil || !bytes.Contains(file, got[bytes.Index(got, []byte(`"recoverySalt"`)):bytes.Index(got, []byte(`"recoverySalt"`))+40]) {
		t.Fatalf("the recovery file's bundle lacks the salt: %v", err)
	}
	k.Close()

	// On another host: the bundle with the salt restores, the bare one cannot.
	fresh := openPlain(t, t.TempDir(), nil)
	err = fresh.RestoreFromConsole(keystore.ModeFile, nil, rc, bare)
	var e *Error
	if !errors.As(err, &e) || e.Code != keystore.CodeBadRequest || !bytes.Contains([]byte(e.Msg), []byte("downloaded before")) {
		t.Fatalf("a bundle without the salt on another host: %v", err)
	}
	if err := fresh.RestoreFromConsole(keystore.ModeFile, nil, rc, got); err != nil {
		t.Fatalf("restore from one bundle: %v", err)
	}
	if !opens(t, fresh, rec) {
		t.Error("the keystore restored from one bundle does not open the keys")
	}
	// On its own keystore the bare bundle serves: the keystore has the salt.
	sealedDir := t.TempDir()
	own, ownCode := finished(t, sealedDir, keystore.ModePassphrase)
	ownBundle, _ := os.ReadFile(bundlePath(sealedDir, 1))
	ob, _ := parseBundle(ownBundle)
	ob.RecoverySalt = nil
	ownBare, _ := json.Marshal(ob)
	own.Close()
	if err := os.Remove(bundlePath(sealedDir, 1)); err != nil {
		t.Fatal(err)
	}
	own = openPlain(t, sealedDir, nil)
	if err := own.RestoreFromConsole(keystore.ModeFile, nil, ownCode, ownBare); err != nil {
		t.Errorf("an old bundle on its own keystore: %v", err)
	}
}

// TestRecoveryFileCountsAsDownloaded: taking the recovery file is taking
// every version's bundle, which is what finishing a setup waits for.
func TestRecoveryFileCountsAsDownloaded(t *testing.T) {
	k := openPlain(t, t.TempDir(), nil)
	if _, err := k.RecoveryFile(); code(t, err) != keystore.CodeUninitialised {
		t.Errorf("before init: %v", err)
	}
	if _, err := k.InitFromConsole(keystore.ModeFile, nil); err != nil {
		t.Fatal(err)
	}
	if _, err := k.ConfirmRecovery(1); code(t, err) != keystore.CodeRefused {
		t.Fatalf("finished before anything was downloaded: %v", err)
	}
	if _, err := k.RecoveryFile(); err != nil {
		t.Fatal(err)
	}
	if v := k.Status().Versions[0]; v.BundleTakenAt == nil {
		t.Fatalf("the recovery file's download was not recorded: %+v", v)
	}
	if _, err := k.ConfirmRecovery(1); err != nil {
		t.Errorf("finish after the recovery file: %v", err)
	}
}

// TestRestoreAtTheHost: the host's restore chooses the protection as init
// does, and takes the key file only with the setting.
func TestRestoreAtTheHost(t *testing.T) {
	old, rc := finished(t, t.TempDir(), keystore.ModeFile)
	rec := escrowUnder(t, old, "key1")
	file, err := old.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	fresh := openPlain(t, t.TempDir(), nil)
	if err := fresh.Restore(keystore.ModeFile, nil, rc, file); code(t, err) != keystore.CodeRefused {
		t.Errorf("the key file at the host without the setting: %v", err)
	}
	if err := fresh.Restore("", nil, rc, file); code(t, err) != keystore.CodeBadRequest {
		t.Errorf("no passphrase on a host without a TPM: %v", err)
	}
	if err := fresh.Restore("", []byte(testPass), rc, file); err != nil {
		t.Fatalf("restore: %v", err)
	}
	if st := fresh.Status(); st.Mode != keystore.ModePassphrase || st.State != keystore.StateUnsealed || !opens(t, fresh, rec) {
		t.Errorf("after the host's restore: %+v", st)
	}
}

// TestRestoreOnTheSockets: the console's restore and recovery file are on the
// service socket; the host's restore is on the admin socket only.
func TestRestoreOnTheSockets(t *testing.T) {
	old, rc := finished(t, t.TempDir(), keystore.ModeFile)
	file, err := old.RecoveryFile()
	if err != nil {
		t.Fatal(err)
	}
	k := openPlain(t, t.TempDir(), nil)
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
	srv := &Server{KS: k, ServiceUIDs: []uint32{uid}, AdminUID: uid, ConsoleSetup: true, ReadTimeout: 5 * time.Second}
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() { _ = srv.Serve(ctx, svc, adm); close(done) }()
	t.Cleanup(func() { cancel(); <-done })
	sc := &keystore.Client{Path: filepath.Join(dir, "s.sock"), Timeout: 30 * time.Second}
	ac := &keystore.Client{Path: filepath.Join(dir, "a.sock"), Timeout: 30 * time.Second}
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
	bg := context.Background()
	if _, err := sc.Do(bg, keystore.Request{Op: keystore.OpRestore, Mode: keystore.ModePassphrase, Passphrase: []byte(testPass), Code: rc, File: file}); remote(err) != keystore.CodeDenied {
		t.Errorf("the host's restore on the service socket: %v", err)
	}
	if _, err := sc.Do(bg, keystore.Request{Op: keystore.OpWebRecoveryFile}); remote(err) != keystore.CodeUninitialised {
		t.Errorf("the recovery file of a keystore that was never set up: %v", err)
	}
	r, err := sc.Do(bg, keystore.Request{Op: keystore.OpWebRestore, Mode: keystore.ModeFile, Code: append([]byte(nil), rc...), File: append([]byte(nil), file...)})
	if err != nil || r.Status == nil || r.Status.State != keystore.StateUnsealed || r.Status.Primary != 1 {
		t.Fatalf("restore over the service socket: %+v %v", r, err)
	}
	got, err := sc.Do(bg, keystore.Request{Op: keystore.OpWebRecoveryFile})
	if err != nil || !bytes.Equal(got.File, file) {
		t.Errorf("the recovery file over the socket: %v", err)
	}
	if _, err := ac.Do(bg, keystore.Request{Op: keystore.OpRestore, Mode: keystore.ModePassphrase, Passphrase: []byte(testPass), Code: append([]byte(nil), rc...), File: file}); remote(err) != keystore.CodeRefused {
		t.Errorf("the host's restore over an open keystore: %v", err)
	}
}
