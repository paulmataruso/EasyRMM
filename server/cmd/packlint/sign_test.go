package main

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The signing writer (ADR-0078, section 10): a key is made, the content is checked and signed, the signature verifies
// against the printed public key, and a changed manifest, a wrong key or a missing key does not.
func TestSignWritesAManifestSignatureThatVerifies(t *testing.T) {
	dir := copyContent(t)
	keyFile := filepath.Join(t.TempDir(), "release.key")

	code, out, errs := lint(t, "-genkey", "-key-file", keyFile)
	if code != 0 || !strings.Contains(out, "release public key:") {
		t.Fatalf("genkey: %d %s %s", code, out, errs)
	}
	pub := strings.TrimSpace(out[strings.Index(out, "release public key:")+len("release public key:"):])
	if st, err := os.Stat(keyFile); err != nil || st.Mode().Perm() != 0o600 {
		t.Errorf("the key file is not private: %v %v", st, err)
	}
	if code, _, _ := lint(t, "-genkey", "-key-file", keyFile); code == 0 {
		t.Error("a key was written over another")
	}

	// The placeholder in the source tree is unsigned, so a commercial verify says so.
	if code, _, _ := lint(t, "-verify", "-pubkey", pub, "-dir", dir); code == 0 {
		t.Error("an unsigned manifest verified")
	}
	if code, out, errs := lint(t, "-sign", "-key-file", keyFile, "-dir", dir); code != 0 || !strings.Contains(out, "public key "+pub) {
		t.Fatalf("sign: %d %s %s", code, out, errs)
	}
	if code, out, errs := lint(t, "-verify", "-pubkey", pub, "-dir", dir); code != 0 {
		t.Fatalf("verify: %d %s %s", code, out, errs)
	}
	if code, _, _ := lint(t, "-verify", "-pubkey", strings.Repeat("00", 32), "-dir", dir); code == 0 {
		t.Error("another key verified the signature")
	}

	// Changing the manifest breaks it.
	mf := filepath.Join(dir, "manifest.json")
	b, err := os.ReadFile(mf)
	if err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(mf, append(b, ' '), 0o600); err != nil {
		t.Fatal(err)
	}
	if code, _, _ := lint(t, "-verify", "-pubkey", pub, "-dir", dir); code == 0 {
		t.Error("a changed manifest verified")
	}

	// No key, no signature; content that fails the lint is not signed.
	t.Setenv("EASYRMM_PACK_SIGNING_KEY", "")
	if code, _, _ := lint(t, "-sign", "-dir", dir); code != 2 {
		t.Errorf("sign without a key: %d", code)
	}
	if err := os.WriteFile(filepath.Join(dir, "sources.json"), []byte("{}"), 0o600); err != nil {
		t.Fatal(err)
	}
	if code, _, _ := lint(t, "-sign", "-key-file", keyFile, "-dir", dir); code != 1 {
		t.Errorf("sign of bad content: %d", code)
	}
}
