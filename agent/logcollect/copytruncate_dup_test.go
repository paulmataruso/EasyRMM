package logcollect

import (
	"strings"
	"testing"
)

// After a copytruncate of a quiet file (E read, F written, copy and truncate,
// G written) every line is emitted exactly once, whatever the copy is named:
// the rotated copy also holds the lines E that were read from the live file.
func TestCopytruncateOfAQuietFileEmitsEveryLineOnce(t *testing.T) {
	for _, suffix := range []string{"-20261214", ".0", ".old", ".1"} {
		t.Run(suffix, func(t *testing.T) {
			c := newCopytruncateFixture(t)
			c.append(0, 2) // E
			var all []string
			got, cur := c.read("", 1000)
			all = append(all, got...)
			c.append(3, 7) // F
			c.copyAndTruncate(c.path + suffix)
			c.append(8, 10) // G
			for range 6 {
				got, cur = c.read(cur, 1000)
				all = append(all, got...)
			}
			if strings.Join(all, "") != numbers(0, 10) {
				t.Fatalf("lines %v", all)
			}
			c.append(11, 11)
			if got, _ = c.read(cur, 1000); strings.Join(got, "") != numbers(11, 11) {
				t.Fatalf("after: %v", got)
			}
		})
	}
}
