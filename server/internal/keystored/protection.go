package keystored

import (
	"crypto/subtle"
	"errors"
	"os"
	"path/filepath"
	"regexp"
	"slices"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// Changing how the keystore's key is protected, without a restore (ADR-0081,
// amended 2026-12-03).
//
// KEY MATERIAL: this file holds every KEK version in memory (k.keks) and seals
// it again under another protector. It adds no primitive: the protectors are
// the ones init and restore use (newProtector, Seal), the KEKs are the ones
// already open, and nothing here derives, wraps or opens anything else. The
// recovery bundles are untouched: they hold the same KEKs under the recovery
// key, whatever protects them on this host.

// ChangeProtection seals every KEK version again under another protection
// (mode, with its new passphrase for the passphrase mode) and makes that the
// keystore's. It runs only on a keystore that is open with every version,
// since a version it cannot open could not be sealed again, and it is
// all-or-nothing:
//
//  1. every new sealed key is made in memory (a protector that fails writes
//     nothing);
//  2. the new set is written to files of its own generation, beside the old,
//     and each file is read back and opened with the new protector, so that a
//     protector that seals what it cannot open again is never committed;
//  3. state.json, which names the generation, is saved atomically: that save
//     is the commit. A crash before it leaves the old state and its files, as
//     they were; a crash after it leaves the new, and the old files are
//     removed on the next start;
//  4. the old files are removed and the old protector's wrap key is wiped.
//
// A passphrase keystore must be given its current passphrase, so that a
// console left open is not enough to change what protects the keys. A wrong
// one is counted like a wrong unseal. Changing to the protection already in
// force, other than to a new passphrase, is refused as nothing to do.
func (k *Keystore) ChangeProtection(mode string, passphrase, current []byte) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	if err := k.tooManyWrong(); err != nil {
		return err
	}
	if mode != keystore.ModeTPM && mode != keystore.ModePassphrase && mode != keystore.ModeFile {
		return fail(keystore.CodeBadRequest, "choose how the keystore's key is protected: tpm, passphrase or file")
	}
	if len(k.keks) == 0 {
		return fail(keystore.CodeSealed, "the keystore is sealed: unseal it first")
	}
	for _, rec := range k.st.Versions {
		if k.keks[rec.Version] == nil {
			return fail(keystore.CodeRefused, "key version %d is not open, so the protection cannot be changed: restore the keystore first", rec.Version)
		}
	}
	if mode == k.st.Mode && mode != keystore.ModePassphrase {
		return fail(keystore.CodeRefused, "the keystore's key is protected that way already")
	}
	if old, ok := k.prot.(*passProtector); ok {
		if len(current) == 0 {
			return fail(keystore.CodeBadRequest, "the current passphrase is needed")
		}
		if !old.Matches(current) {
			k.wrong = append(k.wrong, k.opts.Now())
			return fail(keystore.CodeDenied, "the current passphrase is not the keystore's")
		}
	}
	next, salt, err := k.newProtector(mode, passphrase)
	if err != nil {
		return err
	}
	lockNew := func() {
		if p, ok := next.(*passProtector); ok {
			p.Lock()
		}
	}
	versions := make([]int, 0, len(k.st.Versions))
	for _, rec := range k.st.Versions {
		versions = append(versions, rec.Version)
	}
	blobs := make(map[int][]byte, len(versions))
	// In the file mode a sealed key is the key itself: wipe the copies.
	defer func() {
		for _, b := range blobs {
			zero(b)
		}
	}()
	for _, v := range versions {
		b, err := next.Seal(v, k.keks[v].Bytes())
		if err != nil {
			lockNew()
			return err
		}
		blobs[v] = b
	}
	gen := k.st.BlobGen + 1
	written := []string{}
	undo := func() {
		for _, name := range written {
			_ = os.Remove(name)
		}
		lockNew()
	}
	for _, v := range versions {
		name := blobPathGen(k.opts.Dir, v, gen)
		if err := writeFileAtomic(name, blobs[v], 0o600); err != nil {
			undo()
			return err
		}
		written = append(written, name)
		if err := proveSealed(next, v, name, k.keks[v].Bytes()); err != nil {
			undo()
			k.opts.Log.Error("keystore: the new protection did not open what it sealed", "version", v, "mode", mode, "error", err)
			return fail(keystore.CodeRefused, "the new protection could not open the key it sealed, so nothing was changed")
		}
	}
	st := *k.st
	st.Mode, st.Salt, st.BlobGen = mode, salt, gen
	st.Versions = slices.Clone(k.st.Versions)
	for i := range st.Versions {
		st.Versions[i].Mode = mode
	}
	if err := saveState(k.opts.Dir, &st); err != nil {
		undo()
		return err
	}
	// Committed. What the old state named is now unreferenced.
	oldGen := k.st.BlobGen
	if old, ok := k.prot.(*passProtector); ok {
		old.Lock()
	}
	k.st, k.prot = &st, next
	for _, v := range versions {
		if err := os.Remove(blobPathGen(k.opts.Dir, v, oldGen)); err != nil && !errors.Is(err, os.ErrNotExist) {
			k.opts.Log.Warn("keystore: a sealed key of the old protection could not be removed", "version", v, "error", err)
		}
	}
	k.wrong = nil
	return nil
}

// proveSealed opens the sealed key in a file with a protector, as the next
// start will, and compares it with the key held.
func proveSealed(p protector, version int, path string, want []byte) error {
	blob, err := os.ReadFile(path) //nolint:gosec // a file of the state directory
	if err != nil {
		return err
	}
	defer zero(blob)
	got, err := p.Unseal(version, blob)
	if err != nil {
		return err
	}
	defer zero(got)
	if subtle.ConstantTimeCompare(got, want) != 1 {
		return errors.New("the key read back is not the key sealed")
	}
	return nil
}

// sealedName matches the sealed-key files a state may name.
var sealedName = regexp.MustCompile(`^kek-v\d+\.sealed(\.g\d+)?$`)

// dropOrphanBlobs removes sealed-key files the state does not name: what a
// change of protection left when it ended between its commit and the removal
// of the old files, or before its commit. Called when the keystore opens.
func (k *Keystore) dropOrphanBlobs() {
	entries, err := os.ReadDir(k.opts.Dir)
	if err != nil {
		return
	}
	named := map[string]bool{}
	for _, rec := range k.st.Versions {
		named[filepath.Base(k.blobPath(rec.Version))] = true
	}
	for _, e := range entries {
		if e.IsDir() || !sealedName.MatchString(e.Name()) || named[e.Name()] {
			continue
		}
		if err := os.Remove(filepath.Join(k.opts.Dir, e.Name())); err == nil {
			k.opts.Log.Info("keystore: removed a sealed key no state names", "file", e.Name())
		}
	}
}
