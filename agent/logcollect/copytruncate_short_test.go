package logcollect

import (
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// A log shorter than the print (256 bytes) at the last read is the common
// case on a quiet server: the rotated copy must still be found (proof rc.39
// row 8: nginx error.log with three short lines).
func TestCopytruncateOfAShortFileIsRecovered(t *testing.T) {
	c := newCopytruncateFixture(t)
	c.append(0, 1) // two lines, well under 256 bytes
	var all []string
	got, cur := c.read("", 1000)
	all = append(all, got...)
	c.append(2, 3)
	c.copyAndTruncate(c.path + ".1")
	c.append(4, 4)
	for range 5 {
		got, cur = c.read(cur, 1000)
		all = append(all, got...)
	}
	if strings.Join(all, "") != numbers(0, 4) {
		t.Fatalf("short file: %v", all)
	}
	c.append(5, 5)
	if got, _ = c.read(cur, 1000); strings.Join(got, "") != numbers(5, 5) {
		t.Fatalf("after: %v", got)
	}
}

// A short file that grows past the print between reads is still the same file.
func TestShortPrintSurvivesGrowth(t *testing.T) {
	c := newCopytruncateFixture(t)
	c.append(0, 0)
	_, cur := c.read("", 1000)
	c.append(1, 20)
	got, cur := c.read(cur, 1000)
	if strings.Join(got, "") != numbers(1, 20) {
		t.Fatalf("growth: %v", got)
	}
	c.append(21, 21)
	if got, _ = c.read(cur, 1000); strings.Join(got, "") != numbers(21, 21) {
		t.Fatalf("after growth: %v", got)
	}
}

// logrotate's dateext names the copy error.log-20261212, not error.log.1.
func TestAppFilePathsIncludesDatedSiblingsNotCompressed(t *testing.T) {
	d := t.TempDir()
	live := filepath.Join(d, "error.log")
	for _, n := range []string{"error.log", "error.log-20261212", "error.log.2.gz", "error.log-20261211.gz", "other.log"} {
		if err := os.WriteFile(filepath.Join(d, n), []byte("x\n"), 0o644); err != nil {
			t.Fatal(err)
		}
	}
	var names []string
	for _, p := range AppFilePaths([]string{live}, 16) {
		names = append(names, filepath.Base(p))
	}
	if len(names) != 2 || !strings.Contains(strings.Join(names, ","), "error.log-20261212") {
		t.Fatalf("%v", names)
	}
}
