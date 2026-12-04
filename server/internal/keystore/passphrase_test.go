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
	parts := strings.Split(a, "-")
	if len(parts) != PassphraseWords || len(a) < MinPassphrase {
		t.Fatalf("passphrase %q", a)
	}
	for _, p := range parts {
		if !seen[p] {
			t.Errorf("%q is not on the list", p)
		}
	}
	if a == b {
		t.Error("two passphrases are equal")
	}
	if _, err := GeneratePassphrase(5); err == nil {
		t.Error("five words were accepted")
	}
}
