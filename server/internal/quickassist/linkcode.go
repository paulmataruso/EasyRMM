package quickassist

import (
	"crypto/sha256"
	"strings"
)

// The link code (ADR-0080) is nine characters the link page shows beside the
// download. It is the way in when the program has no ticket attached (a signed
// program cannot carry one): the user types the server's address and the code,
// and the server hands the runner the same signed ticket a download would.
//
// The code is made from the link's token, so the page, which has the token in
// its address, can show it without the server keeping it: only the code's hash
// is stored. Nine characters of a 32-letter alphabet are 45 bits; guessing is
// limited by the per-address limit on downloads, and a code works only while
// its link does.

// codeAlphabet has no 0, 1, I or O, which are read as each other.
const codeAlphabet = "23456789ABCDEFGHJKLMNPQRSTUVWXYZ"

// CodeLen is the length of a link code.
const CodeLen = 9

// LinkCode is the code of the link with this token, as nine characters.
func LinkCode(token string) string {
	sum := sha256.Sum256([]byte("easyrmm quick assist link code\x00" + token))
	b := make([]byte, CodeLen)
	for i := range b {
		b[i] = codeAlphabet[sum[i]&31]
	}
	return string(b)
}

// FormatCode shows a code in three groups of three, as it is read aloud.
func FormatCode(code string) string {
	if len(code) != CodeLen {
		return code
	}
	return code[:3] + "-" + code[3:6] + "-" + code[6:]
}

// NormalizeCode reads what a person typed: capitals or small letters, with or
// without dashes and spaces. It reports false for anything that is not a code.
func NormalizeCode(in string) (string, bool) {
	in = strings.ToUpper(strings.NewReplacer("-", "", " ", "").Replace(strings.TrimSpace(in)))
	if len(in) != CodeLen {
		return "", false
	}
	for _, r := range in {
		if !strings.ContainsRune(codeAlphabet, r) {
			return "", false
		}
	}
	return in, true
}
