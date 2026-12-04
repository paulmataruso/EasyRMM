package keystored

import (
	"bytes"
	"crypto/rand"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"log/slog"
	"os"
	"path/filepath"
	"slices"
	"sync"
	"time"

	"github.com/google/go-tpm/tpm2/transport"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// Error is a failure with a code the server maps to a state or a message.
type Error struct {
	Code string
	Msg  string
}

func (e *Error) Error() string { return e.Msg }

func fail(code, format string, a ...any) *Error {
	return &Error{Code: code, Msg: fmt.Sprintf(format, a...)}
}

// MinPassphrase is the shortest passphrase init accepts.
const MinPassphrase = 16

// A console's wrong passphrases and recovery codes are counted: after
// WrongAttempts of them within WrongWindow the keystore refuses another until
// the oldest is that old. The host's commands are not counted.
const (
	WrongAttempts = 5
	WrongWindow   = 10 * time.Minute
)

// Options configure a Keystore.
type Options struct {
	// Dir is the state directory.
	Dir string
	// Mode names the protection mode to use at init: "" chooses TPM where
	// the TPM device exists and a passphrase otherwise; "file" is the
	// opt-in stand-in and is the only way to get it (EASYRMM_KEYSTORE_MODE).
	Mode string
	// OpenTPM opens the TPM; nil uses the kernel's /dev/tpmrm0. Tests give
	// a simulator.
	OpenTPM func() (transport.TPMCloser, error)
	// HasTPM says whether to choose TPM mode when Mode is empty; nil checks
	// that the device exists.
	HasTPM func() bool
	Log    *slog.Logger
	Now    func() time.Time
	// Limits override the plaintext-read limits; zero fields use the
	// keystore package's. Tests shorten them.
	Limits Limits
	// CredentialLimits override the limits on credential reads; the zero
	// value uses CredentialLimits.
	CredentialLimits Limits
	// ExportLimits override the limits on exported credential records; the
	// zero value uses ExportLimits.
	ExportLimits Limits
}

// Keystore holds the KEK versions and does every wrap and check. It is safe
// for concurrent use; one lock covers all, which suffices at the rates
// escrow runs at.
type Keystore struct {
	mu   sync.Mutex
	opts Options
	st   *stateFile
	prot protector
	keks map[int]*Secret
	// detail says why the keystore is sealed, for the console.
	detail      string
	sealedSince time.Time
	log         *journal
	reads       *readCounters
	creds       *readCounters
	exports     *readCounters
	// wrong holds the times of the console's wrong passphrases and codes.
	wrong []time.Time
}

// Open loads the state directory. An uninitialized directory is fine; the
// keystore then says so and waits for init. TPM and file modes unseal here;
// a passphrase keystore stays sealed until Unseal.
func Open(opts Options) (*Keystore, error) {
	if opts.Now == nil {
		opts.Now = time.Now
	}
	if opts.Log == nil {
		opts.Log = slog.New(slog.DiscardHandler)
	}
	if opts.OpenTPM == nil {
		opts.OpenTPM = openHostTPM
	}
	if opts.HasTPM == nil {
		opts.HasTPM = func() bool { _, err := os.Stat(TPMDevice); return err == nil }
	}
	if opts.Mode != "" && opts.Mode != keystore.ModeTPM && opts.Mode != keystore.ModePassphrase && opts.Mode != keystore.ModeFile {
		return nil, fmt.Errorf("keystore: unknown mode %q", opts.Mode)
	}
	if err := os.MkdirAll(filepath.Join(opts.Dir, recoveryDir), 0o700); err != nil {
		return nil, err
	}
	k := &Keystore{opts: opts, keks: map[int]*Secret{}}
	j, entries, err := openJournal(opts.Dir, opts.Now)
	if err != nil {
		return nil, err
	}
	k.log = j
	k.reads = newReadCounters(opts.Limits, keystore.OpReadEscrow, entries, opts.Now())
	credLimits := opts.CredentialLimits
	if credLimits == (Limits{}) {
		credLimits = CredentialLimits
	}
	k.creds = newReadCounters(credLimits, keystore.OpReadCredential, entries, opts.Now())
	expLimits := opts.ExportLimits
	if expLimits == (Limits{}) {
		expLimits = ExportLimits
	}
	k.exports = newExportCounters(expLimits, entries, opts.Now())
	st, err := loadState(opts.Dir)
	if err != nil {
		return nil, err
	}
	if st == nil {
		return k, nil
	}
	k.st = st
	if k.prot, err = k.protectorFor(st); err != nil {
		return nil, err
	}
	k.dropOrphanBlobs()
	k.sealedSince = opts.Now()
	k.unsealAll()
	return k, nil
}

func (k *Keystore) protectorFor(st *stateFile) (protector, error) {
	switch st.Mode {
	case keystore.ModeTPM:
		return tpmProtector{open: k.opts.OpenTPM}, nil
	case keystore.ModePassphrase:
		return &passProtector{salt: st.Salt}, nil
	case keystore.ModeFile:
		return fileProtector{}, nil
	}
	return nil, fmt.Errorf("keystore: the state names an unknown mode %q", st.Mode)
}

// Close destroys every key held in memory.
func (k *Keystore) Close() {
	k.mu.Lock()
	defer k.mu.Unlock()
	k.lockAll()
	k.log.close()
}

func (k *Keystore) lockAll() {
	for v, s := range k.keks {
		s.Destroy()
		delete(k.keks, v)
	}
	if p, ok := k.prot.(*passProtector); ok {
		p.Lock()
	}
}

func (k *Keystore) blobPath(v int) string {
	gen := 0
	if k.st != nil {
		gen = k.st.BlobGen
	}
	return blobPathGen(k.opts.Dir, v, gen)
}

// blobPathGen is where version v's sealed key is in generation gen.
func blobPathGen(dir string, v, gen int) string {
	name := versionFile(v) + ".sealed"
	if gen > 0 {
		name += fmt.Sprintf(".g%d", gen)
	}
	return filepath.Join(dir, name)
}

// unsealAll opens every version the protector can open without a person and
// records why when one cannot. The caller holds the lock (or is Open).
func (k *Keystore) unsealAll() {
	k.detail = ""
	for _, rec := range k.st.Versions {
		if k.keks[rec.Version] != nil {
			continue
		}
		blob, err := os.ReadFile(k.blobPath(rec.Version))
		if err != nil {
			k.detail = fmt.Sprintf("the sealed key of version %d is missing", rec.Version)
			k.opts.Log.Error("keystore: a sealed KEK version cannot be read", "version", rec.Version, "error", err)
			continue
		}
		kek, err := k.prot.Unseal(rec.Version, blob)
		if err != nil {
			switch {
			case errors.Is(err, ErrSealed):
				k.detail = "sealed: waiting for its passphrase"
			case errors.Is(err, ErrTPMPolicy):
				k.detail = "TPM policy changed: restore from the recovery bundle"
			default:
				k.detail = "a KEK version cannot be opened"
			}
			k.opts.Log.Warn("keystore: a KEK version did not unseal", "version", rec.Version, "mode", k.st.Mode, "reason", k.detail)
			continue
		}
		if subtle.ConstantTimeCompare(checkValue(kek), rec.CheckValue) != 1 {
			zero(kek)
			k.detail = fmt.Sprintf("KEK version %d fails its check value", rec.Version)
			k.opts.Log.Error("keystore: a KEK version fails its key check value", "version", rec.Version)
			continue
		}
		s, err := NewSecret(kek)
		zero(kek)
		if err != nil {
			k.detail = "memory for the key could not be locked"
			k.opts.Log.Error("keystore: locking the memory of a KEK failed", "error", err)
			continue
		}
		k.keks[rec.Version] = s
	}
}

// Status says what the keystore is and which versions it holds.
func (k *Keystore) Status() keystore.Status {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.statusLocked()
}

func (k *Keystore) statusLocked() keystore.Status {
	if k.st == nil {
		return keystore.Status{State: keystore.StateUninitialised, Versions: []keystore.KEKVersion{}, TPMAvailable: k.opts.HasTPM()}
	}
	out := keystore.Status{Mode: k.st.Mode, Primary: k.st.primary(), Versions: []keystore.KEKVersion{}, TPMAvailable: k.opts.HasTPM(), LostVersions: slices.Clone(k.st.Lost)}
	for _, r := range k.st.Versions {
		out.Versions = append(out.Versions, keystore.KEKVersion{
			Version: r.Version, CheckValue: fmt.Sprintf("%x", r.CheckValue), Mode: r.Mode, State: r.State,
			Open: k.keks[r.Version] != nil, CreatedAt: r.CreatedAt, RecoveryVerifiedAt: r.RecoveryVerifiedAt,
			Proof: r.Proof, BundleTakenAt: r.BundleTakenAt,
			CanConfirm: r.RecoveryVerifiedAt == nil && (r.SelfChecked || k.st.codeProved()),
		})
	}
	for _, d := range k.st.Destroyed {
		out.Destroyed = append(out.Destroyed, keystore.DestroyedVersion{Version: d.Version, DestroyedAt: d.DestroyedAt})
	}
	out.RecoveryVerified = out.Primary != 0
	if len(k.keks) > 0 {
		out.State = keystore.StateUnsealed
		// A version the data needs may be missing while another opens.
		for _, v := range out.Versions {
			if !v.Open {
				out.Detail = k.detail
			}
		}
		return out
	}
	out.State, out.Detail = keystore.StateSealed, k.detail
	if !k.sealedSince.IsZero() {
		t := k.sealedSince
		out.SealedSince = &t
	}
	return out
}

// chooseMode picks the protection mode for a new keystore. File mode is
// never chosen for the operator: it needs EASYRMM_KEYSTORE_MODE=file, or,
// with fileOK, the console's request for it by name.
func (k *Keystore) chooseMode(requested string, fileOK bool) (string, error) {
	if requested == keystore.ModeFile && k.opts.Mode != keystore.ModeFile && !fileOK {
		return "", fail(keystore.CodeRefused, "file mode needs EASYRMM_KEYSTORE_MODE=file set on purpose")
	}
	mode := k.opts.Mode
	if requested == keystore.ModeTPM || requested == keystore.ModePassphrase || (requested == keystore.ModeFile && fileOK) {
		mode = requested
	}
	switch mode {
	case "":
		if k.opts.HasTPM() {
			return keystore.ModeTPM, nil
		}
		return keystore.ModePassphrase, nil
	}
	return mode, nil
}

// Init makes the keystore: a recovery code, KEK version 1 sealed by the mode,
// and version 1's bundle. It returns the recovery code, shown once and never
// stored, and the bundle's path. The version stays pending, and the keystore
// wraps nothing, until VerifyRecovery proves the bundle opens with the code.
func (k *Keystore) Init(requestedMode string, passphrase []byte) (code []byte, bundleFile string, err error) {
	return k.init(requestedMode, passphrase, false)
}

// InitFromConsole is Init for the console, which names the mode the operator
// chose: "tpm", "passphrase" or "file". The stand-in file mode is accepted by
// name, with no setting at the host.
func (k *Keystore) InitFromConsole(mode string, passphrase []byte) (code []byte, err error) {
	if mode != keystore.ModeTPM && mode != keystore.ModePassphrase && mode != keystore.ModeFile {
		return nil, fail(keystore.CodeBadRequest, "choose how the keystore's key is protected: tpm, passphrase or file")
	}
	code, _, err = k.init(mode, passphrase, true)
	return code, err
}

func (k *Keystore) init(requestedMode string, passphrase []byte, fileOK bool) (code []byte, bundleFile string, err error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st != nil {
		return nil, "", fail(keystore.CodeRefused, "the keystore is already initialized")
	}
	mode, err := k.chooseMode(requestedMode, fileOK)
	if err != nil {
		return nil, "", err
	}
	prot, protSalt, err := k.newProtector(mode, passphrase)
	if err != nil {
		return nil, "", err
	}
	st := &stateFile{Format: stateFormat, Mode: mode, Salt: protSalt}
	st.RecoverySalt = make([]byte, saltSize)
	if _, err := rand.Read(st.RecoverySalt); err != nil {
		return nil, "", err
	}
	code, err = NewRecoveryCode()
	if err != nil {
		return nil, "", err
	}
	priv, pub, err := recoveryKey(code, st.RecoverySalt)
	if err != nil {
		zero(code)
		return nil, "", err
	}
	zero(priv) // only the public half is kept
	st.RecoveryPub = pub

	k.st, k.prot = st, prot
	bf, err := k.addVersionLocked()
	if err != nil {
		k.st, k.prot = nil, nil
		k.lockAll()
		zero(code)
		return nil, "", err
	}
	// The keystore opens the bundle with the code itself, now, while it has
	// the code: that the two restore the KEK is then proved without anyone
	// typing the code back (ConfirmRecovery).
	if err := k.selfCheckLocked(bf, code); err != nil {
		if derr := k.discardLocked(); derr != nil {
			k.opts.Log.Error("keystore: a keystore whose bundle failed its check could not be removed", "error", derr)
		}
		zero(code)
		return nil, "", err
	}
	return code, bf, nil
}

// selfCheckLocked opens the first version's bundle with the recovery code
// and records that it did.
func (k *Keystore) selfCheckLocked(bundleFile string, code []byte) error {
	v, kek, err := openBundle(bundleFile, code, k.st)
	if err != nil {
		return fmt.Errorf("keystore: the new recovery bundle does not open with its code: %w", err)
	}
	zero(kek)
	rec := k.st.version(v)
	rec.SelfChecked = true
	if err := saveState(k.opts.Dir, k.st); err != nil {
		rec.SelfChecked = false
		return err
	}
	return nil
}

// discardLocked removes everything of a keystore that wraps nothing: the
// state first, so that a crash leaves files nothing names, which the next
// init writes over, and never a state without them. When the state cannot be
// removed nothing is changed.
func (k *Keystore) discardLocked() error {
	if err := os.Remove(filepath.Join(k.opts.Dir, stateFileName)); err != nil && !errors.Is(err, os.ErrNotExist) {
		return err
	}
	for _, v := range k.st.Versions {
		for _, name := range []string{k.blobPath(v.Version), bundlePath(k.opts.Dir, v.Version)} {
			if err := os.Remove(name); err != nil && !errors.Is(err, os.ErrNotExist) {
				k.opts.Log.Warn("keystore: a file of a keystore that was discarded could not be removed", "file", filepath.Base(name), "error", err)
			}
		}
	}
	k.lockAll()
	k.st, k.prot, k.detail, k.sealedSince, k.wrong = nil, nil, "", time.Time{}, nil
	return nil
}

// addVersionLocked makes the next KEK version: random 32 bytes sealed by the
// mode, its bundle written, state saved. The version is pending.
func (k *Keystore) addVersionLocked() (bundleFile string, err error) {
	kek := make([]byte, KEKSize)
	defer zero(kek)
	if _, err := rand.Read(kek); err != nil {
		return "", err
	}
	v := k.st.newest() + 1
	blob, err := k.prot.Seal(v, kek)
	if err != nil {
		return "", err
	}
	bundleBytes, err := makeBundle(k.st.RecoveryPub, k.st.RecoverySalt, v, kek)
	if err != nil {
		return "", err
	}
	secret, err := NewSecret(kek)
	if err != nil {
		return "", err
	}
	bundleFile = bundlePath(k.opts.Dir, v)
	rec := versionRecord{Version: v, CheckValue: checkValue(kek), Mode: k.st.Mode, State: "pending", CreatedAt: k.opts.Now().UTC()}
	// The sealed key and bundle go to disk before the state names them, so a
	// crash leaves files nothing refers to and never a name with no file.
	if err := writeFileAtomic(k.blobPath(v), blob, 0o600); err != nil {
		secret.Destroy()
		return "", err
	}
	if err := writeFileAtomic(bundleFile, bundleBytes, 0o600); err != nil {
		secret.Destroy()
		return "", err
	}
	k.st.Versions = append(k.st.Versions, rec)
	if err := saveState(k.opts.Dir, k.st); err != nil {
		k.st.Versions = k.st.Versions[:len(k.st.Versions)-1]
		secret.Destroy()
		return "", err
	}
	k.keks[v] = secret
	return bundleFile, nil
}

// NewVersion makes the next KEK version with its bundle. It is pending, and
// the older version stays primary, until its recovery is verified. It needs
// no recovery code: the keystore holds the code's public half only.
func (k *Keystore) NewVersion() (version int, bundleFile string, err error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return 0, "", fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	if k.st.primary() == 0 {
		return 0, "", fail(keystore.CodeNotVerified, "verify the recovery of the first version before making another")
	}
	if p, ok := k.prot.(*passProtector); ok && p.key == nil {
		return 0, "", fail(keystore.CodeSealed, "%v", ErrSealed)
	}
	bf, err := k.addVersionLocked()
	if err != nil {
		return 0, "", err
	}
	return k.st.newest(), bf, nil
}

// tooManyWrong refuses a console's guess while WrongAttempts wrong ones are
// younger than WrongWindow. The caller holds the lock.
func (k *Keystore) tooManyWrong() error {
	now := k.opts.Now()
	kept := k.wrong[:0]
	for _, t := range k.wrong {
		if now.Sub(t) < WrongWindow {
			kept = append(kept, t)
		}
	}
	k.wrong = kept
	if len(k.wrong) < WrongAttempts {
		return nil
	}
	wait := WrongWindow - now.Sub(k.wrong[0])
	return fail(keystore.CodeLimit, "too many wrong attempts: try again in %d minutes", int(wait.Minutes())+1)
}

// Unseal opens a passphrase keystore for a person at the host.
func (k *Keystore) Unseal(passphrase []byte) error { return k.unseal(passphrase, false) }

// UnsealFromConsole is Unseal for the console: wrong passphrases are counted.
func (k *Keystore) UnsealFromConsole(passphrase []byte) error { return k.unseal(passphrase, true) }

func (k *Keystore) unseal(passphrase []byte, counted bool) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	p, ok := k.prot.(*passProtector)
	if !ok {
		return fail(keystore.CodeRefused, "this keystore is in %s mode and unseals by itself", k.st.Mode)
	}
	if len(k.keks) > 0 {
		// Never replace the wrap key of an open keystore: a wrong passphrase
		// would then seal the next KEK version under the wrong key.
		return fail(keystore.CodeRefused, "the keystore is already unsealed")
	}
	if counted {
		if err := k.tooManyWrong(); err != nil {
			return err
		}
	}
	if err := p.Unlock(passphrase); err != nil {
		return err
	}
	k.unsealAll()
	if len(k.keks) == 0 {
		p.Lock()
		if counted {
			k.wrong = append(k.wrong, k.opts.Now())
		}
		return fail(keystore.CodeDenied, "the passphrase does not open the keystore")
	}
	k.sealedSince = time.Time{}
	k.wrong = nil
	return nil
}

// VerifyRecovery proves a bundle restores a KEK version: it opens the bundle
// with the code and compares the key check value. On success the version is
// marked verified, and when it is the newest it becomes primary.
func (k *Keystore) VerifyRecovery(path string, code []byte) (int, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.verifyRecoveryLocked(path, code, 0)
}

// VerifyRecoveryOf is VerifyRecovery for the console: the bundle is the
// keystore's own of that version, never a path the console names, and wrong
// codes are counted.
func (k *Keystore) VerifyRecoveryOf(version int, code []byte) (int, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return 0, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	if k.st.version(version) == nil {
		return 0, fail(keystore.CodeBadRequest, "this keystore has no KEK version %d", version)
	}
	if err := k.tooManyWrong(); err != nil {
		return 0, err
	}
	v, err := k.verifyRecoveryLocked(bundlePath(k.opts.Dir, version), code, version)
	var e *Error
	if errors.As(err, &e) && e.Code == keystore.CodeDenied {
		k.wrong = append(k.wrong, k.opts.Now())
	}
	if err == nil {
		k.wrong = nil
	}
	return v, err
}

// verifyRecoveryLocked is VerifyRecovery; want, when not 0, is the version
// the bundle must be of. The caller holds the lock.
func (k *Keystore) verifyRecoveryLocked(path string, code []byte, want int) (int, error) {
	if k.st == nil {
		return 0, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	v, kek, err := openBundle(path, code, k.st)
	if err != nil {
		return 0, fail(keystore.CodeDenied, "%v", err)
	}
	zero(kek)
	if want != 0 && v != want {
		return 0, fail(keystore.CodeDenied, "keystore: that bundle is of KEK version %d, not %d", v, want)
	}
	rec := k.st.version(v)
	now := k.opts.Now().UTC()
	prev := *rec
	rec.RecoveryVerifiedAt, rec.State, rec.Proof = &now, "active", keystore.ProofCode
	if err := saveState(k.opts.Dir, k.st); err != nil {
		*rec = prev
		return 0, err
	}
	return v, nil
}

// ConfirmRecovery makes a pending KEK version active on the operator's word
// that the recovery code and the bundle are saved, with no code typed back.
// It needs the version's bundle to have been downloaded through the console,
// and the code to have been shown to open a bundle of this keystore: by the
// keystore itself when it made this version at init, or for another version
// (a later version's bundle is sealed to the same recovery key). What it
// does not prove is that the code the operator wrote down is the right one;
// VerifyRecoveryOf does, at any time.
func (k *Keystore) ConfirmRecovery(version int) (int, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return 0, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	rec := k.st.version(version)
	if rec == nil {
		return 0, fail(keystore.CodeBadRequest, "this keystore has no KEK version %d", version)
	}
	if rec.RecoveryVerifiedAt != nil {
		return version, nil
	}
	if rec.BundleTakenAt == nil {
		return 0, fail(keystore.CodeRefused, "download the recovery bundle of version %d first", version)
	}
	if !rec.SelfChecked && !k.st.codeProved() {
		return 0, fail(keystore.CodeNotVerified, "this keystore was set up before it checked its own recovery bundle: type the recovery code to finish")
	}
	now := k.opts.Now().UTC()
	prev := *rec
	rec.RecoveryVerifiedAt, rec.State, rec.Proof = &now, "active", keystore.ProofSelfCheck
	if err := saveState(k.opts.Dir, k.st); err != nil {
		*rec = prev
		return 0, err
	}
	return version, nil
}

// Bundle returns a KEK version's recovery bundle as the keystore wrote it,
// for the console's download. It opens nothing without the recovery code.
func (k *Keystore) Bundle(version int) ([]byte, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return nil, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	if k.st.version(version) == nil {
		return nil, fail(keystore.CodeBadRequest, "this keystore has no KEK version %d", version)
	}
	bd, err := k.bundleLocked(version)
	if err != nil {
		return nil, fail(keystore.CodeVersionLost, "the recovery bundle of KEK version %d is missing from the keystore's state directory", version)
	}
	// That the bundle left the keystore is what ConfirmRecovery asks for.
	if err := k.markTakenLocked(version, false); err != nil {
		return nil, err
	}
	return json.MarshalIndent(bd, "", "  ")
}

// Reset makes a keystore whose recovery was never proved uninitialised
// again, for an operator who lost the recovery code or the passphrase before
// setup was finished. A keystore wraps nothing until a version's recovery is
// proved (primaryKEK), so no key anywhere depends on what is deleted; once
// any version is proved, Reset refuses for good.
func (k *Keystore) Reset() error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	for _, v := range k.st.Versions {
		if v.RecoveryVerifiedAt != nil || v.State != "pending" {
			return fail(keystore.CodeRefused, "this keystore's recovery was proved and it may hold keys: it cannot be started over")
		}
	}
	return k.discardLocked()
}

// primaryKEK returns the version that wraps and its key, or why there is
// none. The caller holds the lock and must not keep the bytes.
func (k *Keystore) primaryKEK() (int, []byte, error) {
	if k.st == nil {
		return 0, nil, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	v := k.st.primary()
	if v == 0 {
		return 0, nil, fail(keystore.CodeNotVerified, "no KEK version has had its recovery verified")
	}
	s := k.keks[v]
	if s == nil {
		if k.st.Mode == keystore.ModeTPM && k.detail != "" {
			return 0, nil, fail(keystore.CodeTPMPolicy, "%s", k.detail)
		}
		return 0, nil, fail(keystore.CodeSealed, "the keystore is sealed")
	}
	return v, s.Bytes(), nil
}

// kekFor returns a version's key for unwrapping.
func (k *Keystore) kekFor(v int) ([]byte, error) {
	if k.st == nil {
		return nil, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	if k.st.version(v) == nil {
		return nil, fail(keystore.CodeVersionLost, "KEK version %d is not in this keystore", v)
	}
	s := k.keks[v]
	if s == nil {
		if len(k.keks) == 0 {
			return nil, fail(keystore.CodeSealed, "the keystore is sealed")
		}
		return nil, fail(keystore.CodeVersionLost, "KEK version %d is not open", v)
	}
	return s.Bytes(), nil
}

// CreateOrgKey makes an organization's key and wraps it under the primary
// KEK. For "escrow" it is an HPKE pair and the public half is returned; for
// "service" it is 32 random bytes. The private half never leaves except
// wrapped.
func (k *Keystore) CreateOrgKey(org, keyID, purpose string) (pub []byte, wrapped string, version int, err error) {
	if org == "" || keyID == "" || (purpose != "escrow" && purpose != "service" && purpose != "credential") ||
		len(org) > 128 || len(keyID) > 128 {
		return nil, "", 0, fail(keystore.CodeBadRequest, "the organization key request is not valid")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	version, kek, err := k.primaryKEK()
	if err != nil {
		return nil, "", 0, err
	}
	var priv []byte
	if purpose == "escrow" || purpose == "credential" {
		priv, pub, err = escrowcrypto.GenerateKey()
	} else {
		priv = make([]byte, KEKSize)
		_, err = rand.Read(priv)
	}
	if err != nil {
		return nil, "", 0, err
	}
	defer zero(priv)
	wrapped, err = wrap(kek, version, wrapAAD(org, keyID, purpose), priv)
	if err != nil {
		return nil, "", 0, err
	}
	return pub, wrapped, version, nil
}

// VerifyEscrow opens an escrow record inside the keystore, computes its
// fingerprint and returns only keystore.Match or keystore.Mismatch. The
// plaintext exists in this function and is zeroed before it returns. A
// record that does not open, does not parse or does not carry the claimed
// fingerprint is a mismatch; a keystore that cannot try is an error.
func (k *Keystore) VerifyEscrow(wrappedPrivate string, c escrowcrypto.Context, enc, ct, claimed []byte, kind string) (string, error) {
	if kind != escrowcrypto.KindBitLocker && kind != escrowcrypto.KindLUKS {
		return "", fail(keystore.CodeBadRequest, "the kind of the record is not known")
	}
	if !c.Valid() || len(claimed) != escrowcrypto.FingerprintSize {
		return "", fail(keystore.CodeBadRequest, "the escrow check request is not valid")
	}
	ver, sealed, err := parseWrapped(wrappedPrivate)
	if err != nil {
		return "", fail(keystore.CodeBadRequest, "the wrapped key is not in a known format")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	kek, err := k.kekFor(ver)
	if err != nil {
		return "", err
	}
	priv, err := unwrap(kek, sealed, wrapAAD(c.Org, c.OrgKey, "escrow"))
	if err != nil {
		// The wrapped key is not this organization's key: a server error,
		// not a verdict on the record.
		return "", fail(keystore.CodeBadRequest, "the wrapped key does not open for this organization")
	}
	defer zero(priv)
	pt, err := escrowcrypto.Open(priv, c, enc, ct)
	if err != nil {
		return keystore.Mismatch, nil
	}
	defer zero(pt)
	norm, err := escrowcrypto.NormalizeBytes(kind, pt)
	if err != nil {
		return keystore.Mismatch, nil
	}
	fp := escrowcrypto.Fingerprint(c.Protector, norm)
	if subtle.ConstantTimeCompare(fp[:], claimed) != 1 {
		return keystore.Mismatch, nil
	}
	return keystore.Match, nil
}

// ReadRequest is what ReadEscrow needs: the same as an escrow check, and the
// IDs for the log.
type ReadRequest struct {
	RequestID, Record string
	// Kind is the record's kind (bitlocker when empty).
	Kind            string
	Wrapped         string
	Context         escrowcrypto.Context
	Enc, Ciphertext []byte
	Fingerprint     []byte
}

// ReadEscrow opens one escrow record and returns its recovery key (a BitLocker password or a LUKS passphrase),
// normalized, in a slice the caller must zero. It is the only call that
// returns a key (ADR-0081 sections 6 and 7). Before it opens anything it
// checks the keystore's own limits (per organization and in total); the log
// line that says a key left is written before the key is returned, and if
// that cannot be written the key is zeroed and refused. A record that does not
// open, or does not carry the fingerprint the server holds for it, is
// refused: nothing is returned for a record that is not the verified one.
func (k *Keystore) ReadEscrow(r ReadRequest) ([]byte, error) {
	c := r.Context
	if !c.Valid() || len(r.Fingerprint) != escrowcrypto.FingerprintSize || r.RequestID == "" || len(r.RequestID) > 128 || len(r.Record) > 128 {
		return nil, fail(keystore.CodeBadRequest, "the read request is not valid")
	}
	ver, sealed, err := parseWrapped(r.Wrapped)
	if err != nil {
		return nil, fail(keystore.CodeBadRequest, "the wrapped key is not in a known format")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	refuse := func(e *Error) ([]byte, error) {
		k.note(keystore.LogEntry{Op: keystore.OpReadEscrow, Org: c.Org, Record: r.Record, RequestID: r.RequestID, Result: e.Code})
		return nil, e
	}
	kek, err := k.kekFor(ver)
	if err != nil {
		var e *Error
		if errors.As(err, &e) {
			return refuse(e)
		}
		return nil, err
	}
	if e := k.reads.check(c.Org, k.opts.Now()); e != nil {
		return refuse(e)
	}
	priv, err := unwrap(kek, sealed, wrapAAD(c.Org, c.OrgKey, "escrow"))
	if err != nil {
		return refuse(fail(keystore.CodeBadRequest, "the wrapped key does not open for this organization"))
	}
	defer zero(priv)
	pt, err := escrowcrypto.Open(priv, c, r.Enc, r.Ciphertext)
	if err != nil {
		return refuse(fail(keystore.CodeRefused, "the record does not open"))
	}
	defer zero(pt) // norm is a subslice of pt; the caller gets a copy
	kind := r.Kind
	if kind == "" {
		kind = escrowcrypto.KindBitLocker
	}
	norm, err := escrowcrypto.NormalizeBytes(kind, pt)
	if err != nil {
		return refuse(fail(keystore.CodeRefused, "the record is not a recovery key"))
	}
	fp := escrowcrypto.Fingerprint(c.Protector, norm)
	if subtle.ConstantTimeCompare(fp[:], r.Fingerprint) != 1 {
		return refuse(fail(keystore.CodeRefused, "the record is not the verified one"))
	}
	if _, err := k.log.append(keystore.LogEntry{Op: keystore.OpReadEscrow, Org: c.Org, Record: r.Record, RequestID: r.RequestID, Result: "ok", Plaintext: true}); err != nil {
		return nil, fail(keystore.CodeLogBroken, "the keystore cannot write its log, so it returns no key")
	}
	k.reads.add(c.Org, k.opts.Now())
	return bytes.Clone(norm), nil
}

// CredentialRequest is what ReadCredential needs: the record, the
// organization's wrapped credential key and the context the record was
// sealed for, and the IDs for the log.
type CredentialRequest struct {
	RequestID, Record string
	Wrapped           string
	Context           escrowcrypto.Context
	Enc, Ciphertext   []byte
}

// ReadCredential opens one credential's record under the organization's
// credential key, a key pair of its own that never opens a recovery key, and
// returns the secret as it was stored, in a slice the caller must zero. It is
// counted apart from recovery-key reads, with limits of its own, and the log
// line that says a secret left is written before it is returned; if that
// cannot be written the secret is zeroed and refused.
func (k *Keystore) ReadCredential(r CredentialRequest) ([]byte, error) {
	c := r.Context
	if !c.Valid() || r.RequestID == "" || len(r.RequestID) > 128 || len(r.Record) > 128 {
		return nil, fail(keystore.CodeBadRequest, "the read request is not valid")
	}
	ver, sealed, err := parseWrapped(r.Wrapped)
	if err != nil {
		return nil, fail(keystore.CodeBadRequest, "the wrapped key is not in a known format")
	}
	k.mu.Lock()
	defer k.mu.Unlock()
	refuse := func(e *Error) ([]byte, error) {
		k.note(keystore.LogEntry{Op: keystore.OpReadCredential, Org: c.Org, Record: r.Record, RequestID: r.RequestID, Result: e.Code})
		return nil, e
	}
	kek, err := k.kekFor(ver)
	if err != nil {
		var e *Error
		if errors.As(err, &e) {
			return refuse(e)
		}
		return nil, err
	}
	if e := k.creds.check(c.Org, k.opts.Now()); e != nil {
		return refuse(e)
	}
	priv, err := unwrap(kek, sealed, wrapAAD(c.Org, c.OrgKey, "credential"))
	if err != nil {
		return refuse(fail(keystore.CodeBadRequest, "the wrapped key does not open for this organization"))
	}
	defer zero(priv)
	pt, err := escrowcrypto.OpenRaw(priv, c.Info(), r.Enc, r.Ciphertext)
	if err != nil {
		return refuse(fail(keystore.CodeRefused, "the record does not open"))
	}
	if _, err := k.log.append(keystore.LogEntry{Op: keystore.OpReadCredential, Org: c.Org, Record: r.Record, RequestID: r.RequestID, Result: "ok", Plaintext: true}); err != nil {
		zero(pt)
		return nil, fail(keystore.CodeLogBroken, "the keystore cannot write its log, so it returns no secret")
	}
	k.creds.add(c.Org, k.opts.Now())
	return pt, nil
}

// note writes a log line for an operation that returns no key; a failure is
// reported, never fatal.
func (k *Keystore) note(e keystore.LogEntry) {
	if _, err := k.log.append(e); err != nil {
		k.opts.Log.Error("keystore: writing the log failed", "error", err)
	}
}

// LogSince returns the log's entries after seq.
func (k *Keystore) LogSince(seq int64, limit int) (prev string, entries []keystore.LogEntry, err error) {
	prev, entries, err = k.log.since(seq, limit)
	if err != nil {
		return "", nil, fail(keystore.CodeLogBroken, "the keystore's log does not verify or cannot be read")
	}
	return prev, entries, nil
}
