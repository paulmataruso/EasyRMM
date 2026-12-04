package app

import (
	"os"
	"path/filepath"
	"testing"
)

func TestWriteNameReplacesAndRemoves(t *testing.T) {
	dir := t.TempDir()
	if err := writeName(dir, "primary", "https://rmm.example.com"); err != nil {
		t.Fatal(err)
	}
	got, err := os.ReadFile(filepath.Join(dir, "primary"))
	if err != nil || string(got) != "https://rmm.example.com\n" {
		t.Fatalf("primary = %q, %v", got, err)
	}
	if fi, _ := os.Stat(filepath.Join(dir, "primary")); fi.Mode().Perm() != 0o644 {
		t.Fatalf("mode %v", fi.Mode().Perm())
	}
	if err := writeName(dir, "primary", "https://new.example.com"); err != nil {
		t.Fatal(err)
	}
	if got, _ := os.ReadFile(filepath.Join(dir, "primary")); string(got) != "https://new.example.com\n" {
		t.Fatalf("primary after replace = %q", got)
	}
	// Removing a name that is not there is fine; so is removing one that is.
	if err := writeName(dir, "old", ""); err != nil {
		t.Fatal(err)
	}
	if err := writeName(dir, "old", "https://rmm.example.com"); err != nil {
		t.Fatal(err)
	}
	if err := writeName(dir, "old", ""); err != nil {
		t.Fatal(err)
	}
	if _, err := os.Stat(filepath.Join(dir, "old")); !os.IsNotExist(err) {
		t.Fatalf("old still there: %v", err)
	}
	entries, _ := os.ReadDir(dir)
	if len(entries) != 1 {
		t.Fatalf("a temporary file was left: %v", entries)
	}
}

func TestWriteNameInMissingDirFails(t *testing.T) {
	if err := writeName(filepath.Join(t.TempDir(), "none"), "primary", "https://a.example.com"); err == nil {
		t.Fatal("expected an error")
	}
}
