package main

import (
	"path/filepath"
	"strings"
	"testing"
)

func TestSigningRefusesWhatItCannotDo(t *testing.T) {
	dir := copyContent(t)
	if code, _, _ := lint(t, "-genkey"); code != 2 {
		t.Errorf("genkey without a file: %d", code)
	}
	if code, _, _ := lint(t, "-genkey", "-key-file", filepath.Join(t.TempDir(), "missing", "k")); code != 1 {
		t.Errorf("genkey into a missing folder: %d", code)
	}
	if code, _, _ := lint(t, "-sign", "-key-file", filepath.Join(t.TempDir(), "none"), "-dir", dir); code != 1 {
		t.Errorf("sign with a key file that is not there: %d", code)
	}
	t.Setenv("EASYRMM_PACK_SIGNING_KEY", "not hex")
	if code, _, errs := lint(t, "-sign", "-dir", dir); code != 1 || !strings.Contains(errs, "not hex") {
		t.Errorf("sign with a bad key: %d %s", code, errs)
	}
	t.Setenv("EASYRMM_PACK_SIGNING_KEY", strings.Repeat("ab", 32))
	if code, out, errs := lint(t, "-sign", "-dir", dir); code != 0 || !strings.Contains(out, "manifest.sig written") {
		t.Errorf("sign with the key from the environment: %d %s %s", code, out, errs)
	}
	t.Setenv("EASYRMM_PACK_SIGNING_KEY", strings.Repeat("ab", 10))
	if code, _, errs := lint(t, "-sign", "-dir", dir); code != 1 || !strings.Contains(errs, "32 or 64 bytes") {
		t.Errorf("sign with a key of the wrong size: %d %s", code, errs)
	}
}
