package keystored

import (
	"errors"
	"os"
	"strconv"

	"github.com/paulmataruso/easyrmm/server/internal/keystore"
)

// DestroyVersion destroys an old KEK version for good (ADR-0081 section 10):
// its sealed key and its recovery bundle are removed, so a backup that holds
// keys wrapped by it can no longer be opened by this keystore. The caller (the
// server) has checked that no organization key is still wrapped by the version
// and that the retention has passed; what the keystore checks is its own:
// the version is older than the one that wraps, and the recovery code opens
// the version's bundle (the code is the only way back, so typing it is the
// act). Wrong codes are counted as for any console guess. The state names the
// version as destroyed so its number is never used again.
func (k *Keystore) DestroyVersion(version int, code []byte) (int, error) {
	k.mu.Lock()
	defer k.mu.Unlock()
	if k.st == nil {
		return 0, fail(keystore.CodeUninitialised, "the keystore is not initialized")
	}
	rec := k.st.version(version)
	if rec == nil {
		return 0, fail(keystore.CodeBadRequest, "this keystore has no KEK version %d", version)
	}
	if primary := k.st.primary(); primary == 0 || version >= primary {
		return 0, fail(keystore.CodeRefused, "only a version older than the one in use can be destroyed")
	}
	if err := k.tooManyWrong(); err != nil {
		return 0, err
	}
	v, kek, err := openBundle(bundlePath(k.opts.Dir, version), code, k.st)
	if err != nil || v != version {
		k.wrong = append(k.wrong, k.opts.Now())
		return 0, fail(keystore.CodeDenied, "the recovery code does not open the bundle of version %d", version)
	}
	zero(kek)
	k.wrong = nil
	if _, err := k.log.append(keystore.LogEntry{Op: keystore.OpDestroyVersion, Record: "v" + strconv.Itoa(version), Result: "ok"}); err != nil {
		return 0, fail(keystore.CodeLogBroken, "the keystore cannot write its log, so it destroys nothing")
	}
	// The state is the commit: it stops naming the version before its files
	// go, so a crash leaves files nothing refers to and never a name with no
	// file.
	prevVersions, prevDestroyed := k.st.Versions, k.st.Destroyed
	kept := make([]versionRecord, 0, len(k.st.Versions))
	for _, r := range k.st.Versions {
		if r.Version != version {
			kept = append(kept, r)
		}
	}
	k.st.Versions = kept
	k.st.Destroyed = append(append([]destroyedRecord(nil), prevDestroyed...), destroyedRecord{Version: version, DestroyedAt: k.opts.Now().UTC()})
	if err := saveState(k.opts.Dir, k.st); err != nil {
		k.st.Versions, k.st.Destroyed = prevVersions, prevDestroyed
		return 0, err
	}
	if s := k.keks[version]; s != nil {
		s.Destroy()
		delete(k.keks, version)
	}
	var left error
	for _, name := range []string{k.blobPath(version), bundlePath(k.opts.Dir, version)} {
		if err := os.Remove(name); err != nil && !errors.Is(err, os.ErrNotExist) {
			left = err
		}
	}
	if left != nil {
		return version, fail(keystore.CodeInternal, "version %d is destroyed, but a file of it could not be removed: remove it at the host", version)
	}
	return version, nil
}
