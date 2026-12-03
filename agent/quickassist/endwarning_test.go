package quickassist

import (
	"strings"
	"testing"
)

func TestEndWarningSaysWhenAndWhy(t *testing.T) {
	for _, c := range []struct {
		seconds int
		why     string
		want    []string
	}{
		{300, "max_length", []string{"5 minutes", "time limit", "add more time"}},
		{61, "max_length", []string{"2 minutes"}},
		{30, "max_length", []string{"1 minute", "time limit"}},
		{240, "idle", []string{"4 minutes", "nothing has been done"}},
	} {
		got := endWarning(c.seconds, c.why)
		for _, w := range c.want {
			if !strings.Contains(got, w) {
				t.Errorf("%d %s: %q lacks %q", c.seconds, c.why, got, w)
			}
		}
	}
}
