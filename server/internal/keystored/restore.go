package keystored

import (
	"bytes"
	"crypto/rand"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"os"
	"slices"
	"time"

	"github.com/paulmataruso/easyrmm/internal/escrowcrypto"
	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// The recovery file, and restoring a keystore from it (ADR-0081, amended
// 2026-11-30).
//
// A KEK version comes back from three things: its bundle, the recovery code,
// and the installation's recovery salt, which the code is stretched with. The
// salt was kept in the state file only, so a bundle and the code could not
// restore a keystore on another host. A bundle now carries the salt, and the
// recovery file is the salt with every version's bundle in one document. The
// keystore writes it without the code; the console adds the code in the
// browser for the operator who wants one file to keep.

// recoveryFileFormat names the recovery file's layout.
const recoveryFileFormat = keystore.RecoveryFileFormat

// maxRestoreVersions bounds the KEK versions one recovery file carries.
const maxRestoreVersions = 64

// recoveryFile is the document. The console's own fields (the code, a notice,
// when and where it was made) are not read here: the code travels beside the
// file, in a buffer the keystore zeroes.
type recoveryFile struct {
	Format       string   `json:"format"`
	RecoverySalt []byte   `json:"recoverySalt"`
	Bundles      []bundle `json:"bundles"`
}

// parseBundle reads a bundle file.
func parseBundle(b []byte) (*bundle, error) {
	var bd bundle
	dec := json.NewDecoder(bytes.NewReader(b))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&bd); err != nil || bd.Format != bundleFormat {
		return nil, errors.New("keystore: that file is not a recovery bundle")
	}
	return &bd, nil
}

// parseRecoveryFile reads a recovery file, or one bundle as a recovery file
// of one version. A bundle downloaded before bundles carried the salt has
// none, which serves only where the keystore still has its own.
func parseRecoveryFile(b []byte) (*recoveryFile, error) {
	var head struct {
		Format string `json:"format"`
	}
	if err := json.Unmarshal(b, &head); err != nil {
		return nil, errors.New("keystore: that file is not a recovery file")
	}
	var f recoveryFile
	switch head.Format {
	case recoveryFileFormat:
		if err := json.Unmarshal(b, &f); err != nil {
			return nil, errors.New("keystore: that file is not a recovery file")
		}
	case bundleFormat:
		bd, err := parseBundle(b)
		if err != nil {
			return nil, err
		}
		f = recoveryFile{Format: recoveryFileFormat, RecoverySalt: bd.RecoverySalt, Bundles: []bundle{*bd}}
	default:
		return nil, errors.New("keystore: that file is not a recovery file")
	}
	if len(f.Bundles) > maxRestoreVersions {
		return nil, errors.New("keystore: that recovery file holds too many key versions")
	}
	if len(f.RecoverySalt) != 0 && len(f.RecoverySalt) != saltSize {
		return nil, errors.New("keystore: that recovery file is damaged")
	}
	seen := map[int]bool{}
	for i := range f.Bundles {
		bd := &f.Bundles[i]
		if bd.Format != bundleFormat || bd.Version < 1 || seen[bd.Version] {
			return nil, errors.New("keystore: that recovery file is damaged")
		}
		seen[bd.Version] = true
	}
	return &f, nil
}

// unsealBundle opens a bundle with the recovery private key and checks the
// key against the bundle's own check value. The caller zeroes the key.
func unsealBundle(bd *bundle, priv []byte) ([]byte, error) {
	kek, err := escrowcrypto.OpenRaw(priv, bundleInfo(bd.Version, bd.CheckValue), bd.Enc, bd.Ciphertext)
	if err != nil {
		return nil, errors.New("keystore: the recovery bundle does not open with this code")
	}
	if len(kek) != KEKSize || subtle.ConstantTimeCompare(checkValue(kek), bd.CheckValue) != 1 {
		zero(kek)
		return nil, errors.New("keystore: the recovery bundle's key does not match its check value")
	}
	return kek, nil
}

// bundleLocked reads a version's bundle from the state directory, with the
// recovery salt in it: bundles written before they carried it get this
// keystore's. The caller holds the lock.
func (k *Keystore) bundleLocked(version int) (*bundle, error) {
	b, err := os.ReadFile(bundlePath(k.opts.Dir, version)) //nolint:gosec // the keystore's own file, named by a version it holds
	if err != nil {
		return nil, err
	}
	bd, err := parseBundle(b)
	if err != nil {
		return nil, err
	}
	if bd.Version != version {
		return nil, errors.New("keystore: the stored bundle is of another version")
	}
	if len(bd.RecoverySalt) == 0 {
		bd.RecoverySalt = k.st.RecoverySalt
	}
	return bd, nil
}

// markTakenLocked records that versions' bundles left the keystore, which is
// what ConfirmRecovery asks for. all means every version.
func (k *Keystore) markTakenLocked(version int, all bool) error {
	now := k.opts.Now().UTC()
	var changed []*versionRecord
	for i := range k.st.Versions {
		rec := &k.st.Versions[i]
		if (all || rec.Version == version) && rec.BundleTakenAt == nil {
			rec.BundleTakenAt = &now
			changed = append(changed, rec)
		}
	}
	if len(changed) == 0 {
		return nil
	}
	if err := saveState(k.opts.Dir, k.st); err != nil {
		for _, rec := range changed {
			rec.BundleTakenAt = nil
		}
		return err
	}
	return nil
}

// RecoveryFile returns everything a restore needs but the recovery code: the
// recovery salt and every KEK version's bundle. With the code it restores the
// keystore on any host; without the code it opens nothing. Every version's
// bundle then counts as downloaded.
func (k *Keystore) RecoveryFile() ([]byte, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return nil, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	out := recoveryFile{Format: recoveryFileFormat, RecoverySalt: k.st.RecoverySalt, Bundles: []bundle{}}
	for _, rec := range k.st.Versions {
		bd, err := k.bundleLocked(rec.Version)
		if err != nil {
			return nil, fail(keystore.CodeVersionLost, "the recovery bundle of KEK version %d is missing from the keystore's state directory", rec.Version)
		}
		out.Bundles = append(out.Bundles, *bd)
	}
	if err := k.markTakenLocked(0, true); err != nil {
		return nil, err
	}
	return json.MarshalIndent(out, "", "  ")
}

// checkProtection says whether a mode can protect a keystore here, before
// anything costly is done for it.
func (k *Keystore) checkProtection(mode string, passphrase []byte) error {
	switch mode {
	case keystore.ModePassphrase:
		if len(passphrase) < MinPassphrase {
			return fail(keystore.CodeBadRequest, "the passphrase must be at least %d characters", MinPassphrase)
		}
	case keystore.ModeTPM:
		if !k.opts.HasTPM() {
			return fail(keystore.CodeRefused, "no TPM at %s: use passphrase mode", TPMDevice)
		}
	case keystore.ModeFile:
	default:
		return fail(keystore.CodeBadRequest, "unknown mode %q", mode)
	}
	return nil
}

// newProtector makes the protector of a mode for a keystore that is being
// made or restored, with the passphrase mode's new salt.
func (k *Keystore) newProtector(mode string, passphrase []byte) (protector, []byte, error) {
	if err := k.checkProtection(mode, passphrase); err != nil {
		return nil, nil, err
	}
	switch mode {
	case keystore.ModePassphrase:
		salt := make([]byte, saltSize)
		if _, err := rand.Read(salt); err != nil {
			return nil, nil, err
		}
		p := &passProtector{salt: salt}
		if err := p.Unlock(passphrase); err != nil {
			return nil, nil, err
		}
		return p, salt, nil
	case keystore.ModeTPM:
		return tpmProtector{open: k.opts.OpenTPM}, nil, nil
	}
	return fileProtector{}, nil, nil
}

// Restore gives the keystore its KEK versions back from their recovery
// bundles and the recovery code, and protects them as mode says. It serves
// two cases, and never a keystore that is open:
//
//   - a keystore that was never set up here (a new host): file is the old
//     keystore's recovery file, or one bundle that carries the salt; every
//     version in it is restored and in use;
//   - a keystore that is set up and cannot open (a lost passphrase, a TPM
//     whose policy changed): the code must be this keystore's, its own bundles
//     serve and file may supply any that are gone; every version it has must
//     come back, and each keeps its record.
//
// It is for a person at the host; RestoreFromConsole is the console's.
func (k *Keystore) Restore(mode string, passphrase, code, file []byte) error {
	return k.restore(mode, passphrase, code, file, false, Selection{})
}

// Selection narrows a restore to some of the KEK versions (ADR-0081, a
// partial restore). Versions names the ones to bring back; Partial brings back
// every version a bundle can be found for and leaves the rest. With neither,
// every version must come back.
type Selection struct {
	Versions []int
	Partial  bool
}

func (s Selection) partial() bool { return s.Partial || len(s.Versions) > 0 }

// RestorePartial is Restore for a person at the host who brings back only
// some versions. The versions left are kept in the state as lost, so the
// status says which key reads are off until a restore brings them.
func (k *Keystore) RestorePartial(mode string, passphrase, code, file []byte, sel Selection) error {
	return k.restore(mode, passphrase, code, file, false, sel)
}

// RestoreFromConsole is Restore for the console, which names the protection
// (the key file too, by name), and whose wrong codes are counted.
func (k *Keystore) RestoreFromConsole(mode string, passphrase, code, file []byte) error {
	if mode != keystore.ModeTPM && mode != keystore.ModePassphrase && mode != keystore.ModeFile {
		return fail(keystore.CodeBadRequest, "choose how the keystore's key is protected: tpm, passphrase or file")
	}
	return k.restore(mode, passphrase, code, file, true, Selection{})
}

func (k *Keystore) restore(requestedMode string, passphrase, code, file []byte, console bool, sel Selection) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if len(k.keks) > 0 {
		return fail(keystore.CodeRefused, "the keystore is open: there is nothing to restore")
	}
	if console {
		if err := k.tooManyWrong(); err != nil {
			return err
		}
	}
	wrong := func(format string, a ...any) error {
		if console {
			k.wrong = append(k.wrong, k.opts.Now())
		}
		return fail(keystore.CodeDenied, format, a...)
	}
	if len(bytes.TrimSpace(code)) == 0 {
		return fail(keystore.CodeBadRequest, "the recovery code is needed")
	}
	given := &recoveryFile{}
	if len(file) > 0 {
		g, err := parseRecoveryFile(file)
		if err != nil {
			return fail(keystore.CodeBadRequest, "%v", err)
		}
		given = g
	}
	old := k.st
	salt := given.RecoverySalt
	switch {
	case old != nil:
		if len(salt) > 0 && !bytes.Equal(salt, old.RecoverySalt) {
			return wrong("keystore: that recovery file is another keystore's")
		}
		salt = old.RecoverySalt
	case len(given.Bundles) == 0:
		return fail(keystore.CodeBadRequest, "this keystore was never set up here: restoring it needs the recovery file")
	case len(salt) == 0:
		return fail(keystore.CodeBadRequest, "that bundle was downloaded before bundles carried what a restore on another server needs: use the recovery file, or a bundle downloaded since")
	}
	mode, err := k.chooseMode(requestedMode, console)
	if err != nil {
		return err
	}
	if err := k.checkProtection(mode, passphrase); err != nil {
		return err
	}
	priv, pub, err := recoveryKey(code, salt)
	if err != nil {
		return wrong("%v", err)
	}
	defer zero(priv)
	if old != nil && subtle.ConstantTimeCompare(pub, old.RecoveryPub) != 1 {
		return wrong("keystore: that recovery code is not this keystore's")
	}

	// Every version's bundle: the file's, else the keystore's own.
	bundles := map[int]*bundle{}
	for i := range given.Bundles {
		bundles[given.Bundles[i].Version] = &given.Bundles[i]
	}
	if old != nil {
		for v := range bundles {
			if old.version(v) == nil {
				return fail(keystore.CodeBadRequest, "that recovery file has key version %d, which this keystore does not", v)
			}
		}
		for _, rec := range old.Versions {
			if bundles[rec.Version] != nil {
				continue
			}
			bd, err := k.bundleLocked(rec.Version)
			if err != nil {
				if sel.partial() {
					continue
				}
				return fail(keystore.CodeVersionLost, "the recovery bundle of key version %d is gone from this keystore: restore with a recovery file that has it", rec.Version)
			}
			bundles[rec.Version] = bd
		}
	}
	// Every version the sources hold, or the ones chosen. The rest are lost:
	// the state says so and the console shows which key reads are off.
	all := make([]int, 0, len(bundles))
	for v := range bundles {
		all = append(all, v)
	}
	if old != nil {
		for _, rec := range old.Versions {
			if bundles[rec.Version] == nil {
				all = append(all, rec.Version)
			}
		}
	}
	slices.Sort(all)
	all = slices.Compact(all)
	versions := make([]int, 0, len(bundles))
	for v := range bundles {
		if len(sel.Versions) > 0 && !slices.Contains(sel.Versions, v) {
			continue
		}
		versions = append(versions, v)
	}
	slices.Sort(versions)
	for _, v := range sel.Versions {
		if bundles[v] == nil {
			return fail(keystore.CodeVersionLost, "no recovery bundle of key version %d is in the file or in this keystore", v)
		}
	}
	if len(versions) == 0 {
		return fail(keystore.CodeBadRequest, "no key version can be restored from what was given")
	}
	var lost []int
	for _, v := range all {
		if !slices.Contains(versions, v) {
			lost = append(lost, v)
		}
	}
	if old != nil {
		lost = append(lost, old.Lost...)
		slices.Sort(lost)
		lost = slices.Compact(lost)
	}
	keks := map[int][]byte{}
	defer func() {
		for _, kek := range keks {
			zero(kek)
		}
	}()
	for _, v := range versions {
		kek, err := unsealBundle(bundles[v], priv)
		if err != nil {
			return wrong("%v", err)
		}
		keks[v] = kek
		if old != nil && subtle.ConstantTimeCompare(checkValue(kek), old.version(v).CheckValue) != 1 {
			return wrong("keystore: the recovery bundle of key version %d is not this keystore's", v)
		}
	}

	// Protected as the operator chose, sealed in memory first so that a
	// protector that fails writes nothing.
	prot, protSalt, err := k.newProtector(mode, passphrase)
	if err != nil {
		return err
	}
	lock := func() {
		if p, ok := prot.(*passProtector); ok {
			p.Lock()
		}
	}
	blobs := map[int][]byte{}
	for _, v := range versions {
		blob, err := prot.Seal(v, keks[v])
		if err != nil {
			lock()
			return err
		}
		blobs[v] = blob
	}
	now := k.opts.Now().UTC()
	st := &stateFile{Format: stateFormat, Mode: mode, Salt: protSalt, RecoverySalt: salt, RecoveryPub: pub, Lost: lost}
	if old != nil {
		// The sealed keys are written over the files the old state names.
		st.BlobGen = old.BlobGen
		// A version destroyed on purpose stays destroyed: its number is never
		// made again.
		st.Destroyed = slices.Clone(old.Destroyed)
		for _, rec := range old.Versions {
			if !slices.Contains(versions, rec.Version) {
				continue
			}
			rec.Mode = mode
			if rec.RecoveryVerifiedAt == nil {
				// The keystore has now opened this bundle with the code.
				rec.SelfChecked = true
			}
			st.Versions = append(st.Versions, rec)
		}
	} else {
		for _, v := range versions {
			st.Versions = append(st.Versions, versionRecord{
				Version: v, CheckValue: checkValue(keks[v]), Mode: mode, State: "active", CreatedAt: now,
				RecoveryVerifiedAt: &now, Proof: keystore.ProofCode, BundleTakenAt: &now,
			})
		}
	}
	// The sealed keys and the bundles go to disk before the state names them.
	// A failure on a keystore that was never set up removes what was written.
	// On one that was, the state still names the old protection, the bundles
	// open with the code as before, and the restore is run again.
	undo := func() {
		lock()
		if old != nil {
			return
		}
		for _, v := range versions {
			_ = os.Remove(k.blobPath(v))
			_ = os.Remove(bundlePath(k.opts.Dir, v))
		}
	}
	for _, v := range versions {
		bd := *bundles[v]
		bd.RecoverySalt = salt
		raw, err := json.MarshalIndent(bd, "", "  ")
		if err != nil {
			undo()
			return err
		}
		if err := writeFileAtomic(bundlePath(k.opts.Dir, v), raw, 0o600); err != nil {
			undo()
			return err
		}
		if err := writeFileAtomic(k.blobPath(v), blobs[v], 0o600); err != nil {
			undo()
			return err
		}
	}
	if err := saveState(k.opts.Dir, st); err != nil {
		undo()
		return err
	}
	k.lockAll()
	k.st, k.prot, k.detail, k.sealedSince, k.wrong = st, prot, "", time.Time{}, nil
	for _, v := range versions {
		s, err := NewSecret(keks[v])
		if err != nil {
			// On disk it is whole: the next start opens it.
			k.detail = "memory for the key could not be locked"
			k.opts.Log.Error("keystore: locking the memory of a restored KEK failed", "error", err)
			return err
		}
		k.keks[v] = s
	}
	return nil
}
