package main

import (
	"os"
	"path/filepath"
	"testing"
)

// The hardening lock a check leaves behind goes with the agent, and the folders it leaves empty; the manifest
// (what hardening changed) and anything else stays. Proven on a Windows 11 computer, where the lock stayed.
func TestRemoveLeftoversTakesTheHardeningLockAndEmptyFolders(t *testing.T) {
	root := filepath.Join(t.TempDir(), "EasyRMM")
	hardening := filepath.Join(root, "Hardening")
	if err := os.MkdirAll(hardening, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(hardening, "lock"), nil, 0o600); err != nil {
		t.Fatal(err)
	}
	removeLeftovers(root)
	if exists(root) {
		t.Fatalf("the lock's folders are still there")
	}

	// With a manifest, only the lock goes.
	if err := os.MkdirAll(hardening, 0o700); err != nil {
		t.Fatal(err)
	}
	for _, f := range []string{"lock", "manifest.json"} {
		if err := os.WriteFile(filepath.Join(hardening, f), []byte("{}"), 0o600); err != nil {
			t.Fatal(err)
		}
	}
	removeLeftovers(root)
	if exists(filepath.Join(hardening, "lock")) || !exists(filepath.Join(hardening, "manifest.json")) {
		t.Fatal("the lock goes, the manifest stays")
	}

	// A folder with another name is not ours to tidy.
	other := filepath.Join(t.TempDir(), "Other")
	if err := os.MkdirAll(filepath.Join(other, "Hardening"), 0o700); err != nil {
		t.Fatal(err)
	}
	removeLeftovers(other)
	if !exists(other) {
		t.Fatal("a folder not named EasyRMM was removed")
	}
	removeLeftovers("")
}
