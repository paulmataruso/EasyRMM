package keystored

import (
	"bytes"
	"crypto/subtle"
	"encoding/json"
	"os"
	"slices"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// HasLost says the keystore is open and a partial restore left versions out,
// which RestoreLost can bring back.
func (k *Keystore) HasLost() bool {
	k.mu.Lock()
	defer k.mu.Unlock()
	return k.st != nil && len(k.st.Lost) > 0 && len(k.keks) > 0
}

// RestoreLost brings back KEK versions a partial restore left out, into a
// keystore that is open: the recovery file's bundles for the lost versions are
// opened with the recovery code and sealed under the protection already in
// force. Nothing else changes; a version not lost is left alone, and one the
// file lacks stays lost.
func (k *Keystore) RestoreLost(code, file []byte) error {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil || len(k.st.Lost) == 0 || len(k.keks) == 0 || k.prot == nil {
		return fail(keystore.CodeRefused, "no key version is lost on this keystore")
	}
	if len(bytes.TrimSpace(code)) == 0 || len(file) == 0 {
		return fail(keystore.CodeBadRequest, "the recovery code and the recovery file are needed")
	}
	if err := k.tooManyWrong(); err != nil {
		return err
	}
	wrong := func(format string, a ...any) error {
		k.wrong = append(k.wrong, k.opts.Now())
		return fail(keystore.CodeDenied, format, a...)
	}
	given, err := parseRecoveryFile(file)
	if err != nil {
		return fail(keystore.CodeBadRequest, "%v", err)
	}
	if len(given.RecoverySalt) > 0 && !bytes.Equal(given.RecoverySalt, k.st.RecoverySalt) {
		return wrong("keystore: that recovery file is another keystore's")
	}
	priv, pub, err := recoveryKey(code, k.st.RecoverySalt)
	if err != nil {
		return wrong("%v", err)
	}
	defer zero(priv)
	if subtle.ConstantTimeCompare(pub, k.st.RecoveryPub) != 1 {
		return wrong("keystore: that recovery code is not this keystore's")
	}
	type found struct {
		version int
		kek     []byte
		blob    []byte
		raw     []byte
	}
	var got []found
	defer func() {
		for _, f := range got {
			zero(f.kek)
		}
	}()
	for i := range given.Bundles {
		bd := given.Bundles[i]
		if !slices.Contains(k.st.Lost, bd.Version) {
			continue
		}
		kek, err := unsealBundle(&bd, priv)
		if err != nil {
			return wrong("%v", err)
		}
		blob, err := k.prot.Seal(bd.Version, kek)
		if err != nil {
			zero(kek)
			return err
		}
		bd.RecoverySalt = k.st.RecoverySalt
		raw, err := json.MarshalIndent(bd, "", "  ")
		if err != nil {
			zero(kek)
			return err
		}
		got = append(got, found{version: bd.Version, kek: kek, blob: blob, raw: raw})
	}
	if len(got) == 0 {
		return fail(keystore.CodeVersionLost, "that recovery file has none of the lost key versions %v", k.st.Lost)
	}
	now := k.opts.Now().UTC()
	st := *k.st
	st.Versions = slices.Clone(k.st.Versions)
	st.Lost = slices.Clone(k.st.Lost)
	var written []string
	undo := func() {
		for _, p := range written {
			_ = os.Remove(p)
		}
	}
	for _, f := range got {
		for _, w := range []struct {
			path string
			data []byte
		}{{bundlePath(k.opts.Dir, f.version), f.raw}, {k.blobPath(f.version), f.blob}} {
			if err := writeFileAtomic(w.path, w.data, 0o600); err != nil {
				undo()
				return err
			}
			written = append(written, w.path)
		}
		st.Versions = append(st.Versions, versionRecord{
			Version: f.version, CheckValue: checkValue(f.kek), Mode: st.Mode, State: "active", CreatedAt: now,
			RecoveryVerifiedAt: &now, Proof: keystore.ProofCode, BundleTakenAt: &now,
		})
		st.Lost = slices.DeleteFunc(st.Lost, func(v int) bool { return v == f.version })
	}
	slices.SortFunc(st.Versions, func(a, b versionRecord) int { return a.Version - b.Version })
	if err := saveState(k.opts.Dir, &st); err != nil {
		undo()
		return err
	}
	k.st = &st
	for _, f := range got {
		s, err := NewSecret(f.kek)
		if err != nil {
			k.detail = "memory for the key could not be locked"
			k.opts.Log.Error("keystore: locking the memory of a restored KEK failed", "error", err)
			return err
		}
		k.keks[f.version] = s
	}
	return nil
}
