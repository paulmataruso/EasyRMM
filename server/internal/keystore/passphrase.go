package keystore

import (
	"crypto/rand"
	_ "embed" // the word list
	"errors"
	"math/big"
	"strings"
	"sync"
)

// The word list is the EFF large list for passphrases (7,776 words, one per
// line, the dice numbers removed), (c) Electronic Frontier Foundation, licensed
// CC BY 3.0 US: https://www.eff.org/deeplinks/2016/07/new-wordlists-random-passphrases
// It is credited in THIRD_PARTY_NOTICES.md.
//
//go:embed wordlist/eff_large_wordlist.txt
var effLarge string

// PassphraseWords is how many words a generated passphrase has: 6 x 12.9 bits
// is about 77 bits.
const PassphraseWords = 6

var (
	wordsOnce sync.Once
	words     []string
)

func wordList() []string {
	wordsOnce.Do(func() { words = strings.Fields(effLarge) })
	return words
}

// GeneratePassphrase returns n words (PassphraseWords when n is 0) chosen
// uniformly from the list with crypto/rand, joined with hyphens. It is at
// least MinPassphrase characters long.
func GeneratePassphrase(n int) (string, error) {
	if n == 0 {
		n = PassphraseWords
	}
	list := wordList()
	if n < PassphraseWords || len(list) != 7776 {
		return "", errors.New("keystore: the passphrase needs at least six words from the full list")
	}
	top := big.NewInt(int64(len(list)))
	out := make([]string, n)
	for i := range out {
		j, err := rand.Int(rand.Reader, top)
		if err != nil {
			return "", err
		}
		out[i] = list[j.Int64()]
	}
	return strings.Join(out, "-"), nil
}
