package quickassist

import (
	"strings"
	"testing"
)

func TestLinkCodeIsStableNineCharactersOfTheAlphabet(t *testing.T) {
	seen := map[string]bool{}
	for _, tok := range []string{"qal_a", "qal_b", "qap_a", "qal_" + strings.Repeat("A", 43)} {
		c := LinkCode(tok)
		if len(c) != CodeLen || c != LinkCode(tok) || seen[c] {
			t.Fatalf("%q: %q", tok, c)
		}
		seen[c] = true
		for _, r := range c {
			if !strings.ContainsRune(codeAlphabet, r) {
				t.Fatalf("%q has %q", c, r)
			}
		}
		if n, ok := NormalizeCode(FormatCode(c)); !ok || n != c {
			t.Fatalf("round trip of %q: %q %v", c, n, ok)
		}
		if n, ok := NormalizeCode(strings.ToLower(c[:4]) + " " + c[4:]); !ok || n != c {
			t.Fatalf("typed %q: %q %v", c, n, ok)
		}
	}
	if len(FormatCode("ABCDEFGHJ")) != 11 || FormatCode("ABC") != "ABC" {
		t.Fatal("format")
	}
	for _, bad := range []string{"", "ABCDEFGH", "ABCDEFGHJK", "ABCDEFGH0", "ABCDEFGHO", "ABCDEFGH1", "ABCDEFGHI", "ABC-DEF-GH!"} {
		if _, ok := NormalizeCode(bad); ok {
			t.Errorf("%q accepted", bad)
		}
	}
}
