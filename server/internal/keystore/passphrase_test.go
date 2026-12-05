package keystore

import (
	"strings"
	"testing"
)

func TestGeneratedPassphrase(t *testing.T) {
	if got := len(wordList()); got != 7776 {
		t.Fatalf("the list has %d words, want 7776", got)
	}
	seen := map[string]bool{}
	for _, w := range wordList() {
		if seen[w] || strings.ContainsAny(w, "0123456789") {
			t.Fatalf("bad or repeated word %q", w)
		}
		seen[w] = true
	}
	a, err := GeneratePassphrase(0)
	if err != nil {
		t.Fatal(err)
	}
	b, _ := GeneratePassphrase(0)
	// A few list words contain a hyphen ("drop-down"), so the words are counted by walking the list, not by splitting.
	if len(a) < MinPassphrase || !splitsIntoWords(a, seen, PassphraseWords) {
		t.Fatalf("passphrase %q", a)
	}
	if a == b {
		t.Error("two passphrases are equal")
	}
	if _, err := GeneratePassphrase(5); err == nil {
		t.Error("five words were accepted")
	}
}

// splitsIntoWords reports whether s is exactly n words from the list, joined by hyphens.
func splitsIntoWords(s string, list map[string]bool, n int) bool {
	if n == 0 {
		return s == ""
	}
	for i := 0; i <= len(s); i++ {
		if i == len(s) || s[i] == '-' {
			if list[s[:i]] {
				rest := ""
				if i < len(s) {
					rest = s[i+1:]
				} else if n > 1 {
					continue
				}
				if (rest != "" || n == 1) && splitsIntoWords(rest, list, n-1) {
					return true
				}
			}
		}
	}
	return false
}
