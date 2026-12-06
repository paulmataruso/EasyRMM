package main

import (
	"os"
	"path/filepath"
	"testing"
)

// The collector's folder, once the uninstall has emptied it, goes with the
// folders above it; one that still holds something stays, and so does what is
// above it.
func TestRemoveLeftoversKnowsTheCollectorsFolder(t *testing.T) {
	root := filepath.Join(t.TempDir(), "EasyRMM")
	collect := filepath.Join(root, "Collect")
	if err := os.MkdirAll(collect, 0o700); err != nil {
		t.Fatal(err)
	}
	removeLeftovers(root)
	if exists(root) {
		t.Fatal("an empty Collect folder kept EasyRMM's folder")
	}
	if err := os.MkdirAll(collect, 0o700); err != nil {
		t.Fatal(err)
	}
	if err := os.WriteFile(filepath.Join(collect, "1.blk"), []byte("x"), 0o600); err != nil {
		t.Fatal(err)
	}
	removeLeftovers(root)
	if !exists(filepath.Join(collect, "1.blk")) {
		t.Fatal("blocks the server has not acknowledged were deleted")
	}
}
