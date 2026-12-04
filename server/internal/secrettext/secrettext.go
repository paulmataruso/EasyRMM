// Package secrettext finds lines of text that look like a secret (ADR-0066,
// "Secrets in text"), for the places people write free text: pages, contacts'
// notes, places and assets' notes.
package secrettext

import (
	"regexp"
	"strconv"
	"strings"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Secrets in text (ADR-0066, "Secrets in text"). A warning, never a
// refusal: the save is refused once with the numbers of the lines that look
// like a secret, never their text, and goes through when the caller says it
// was acknowledged. Lines that look like secrets are never search terms.

// secretShapes are what a line is matched against. Each is a kind of text
// people paste into documentation by mistake, with where its shape comes
// from.
var secretShapes = []*regexp.Regexp{
	// A word such as password, PIN, secret, API key or token, then : or =
	// and a value on the same line.
	regexp.MustCompile(`(?i)\b(password|passwd|pwd|passcode|pin|secret|api[ _-]?key|token)\b[ \t]*[:=][ \t]*\S`),
	// EasyRMM's own agent and enrollment tokens (internal/agentproto).
	regexp.MustCompile(`\bert_[A-Za-z0-9_-]{16,}`),
	// AWS access key IDs (AWS documentation: "AKIA" and 16 more).
	regexp.MustCompile(`\b(AKIA|ASIA)[0-9A-Z]{16}\b`),
	// GitHub tokens (ghp_, gho_, ghu_, ghs_, ghr_ and 36 or more).
	regexp.MustCompile(`\bgh[pousr]_[A-Za-z0-9]{36,}\b`),
	// Slack tokens (xoxb-, xoxp- and others).
	regexp.MustCompile(`\bxox[abposr]-[A-Za-z0-9-]{10,}`),
	// JSON Web Tokens: three base64url parts, the first two starting eyJ.
	regexp.MustCompile(`\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}`),
}

var (
	pemBegin = regexp.MustCompile(`-----BEGIN [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----`)
	pemEnd   = regexp.MustCompile(`-----END [A-Z0-9 ]*PRIVATE KEY( BLOCK)?-----`)
)

// secretLineSet reports, for each line of text, whether it looks like a
// secret. A private key block is secret from its first line to its last.
func secretLineSet(text string) []bool {
	lines := strings.Split(text, "\n")
	out := make([]bool, len(lines))
	inKey := false
	for i, l := range lines {
		switch {
		case inKey:
			out[i] = true
			if pemEnd.MatchString(l) {
				inKey = false
			}
		case pemBegin.MatchString(l):
			out[i] = true
			inKey = !pemEnd.MatchString(l)
		default:
			for _, re := range secretShapes {
				if re.MatchString(l) {
					out[i] = true
					break
				}
			}
		}
	}
	return out
}

// Lines returns the 1-based numbers of the lines of text that look
// like a secret and are new or changed since old (a line that is in old,
// word for word, was seen at an earlier save and is not raised again). A
// new page passes an empty old.
func Lines(old, text string) []int {
	seen := map[string]bool{}
	if old != "" {
		for _, l := range strings.Split(old, "\n") {
			seen[l] = true
		}
	}
	var out []int
	lines := strings.Split(text, "\n")
	for i, secret := range secretLineSet(text) {
		if secret && !seen[lines[i]] {
			out = append(out, i+1)
		}
	}
	return out
}

// Without is text with every line that looks like a secret
// removed: what search terms are taken from.
func Without(text string) string {
	lines := strings.Split(text, "\n")
	set := secretLineSet(text)
	keep := lines[:0:0]
	for i, l := range lines {
		if !set[i] {
			keep = append(keep, l)
		}
	}
	return strings.Join(keep, "\n")
}

// Conflict is the answer to a save whose text has lines that look like a
// secret and was not acknowledged: 409 secret_like_text with the lines'
// numbers, never their text. what names where the text would be kept ("a
// page", "a note").
func Conflict(what string, lines []int) error {
	return apperr.ConflictLines("secret_like_text",
		"Some lines look like a password, a key or a token. Store secrets in a credential, not in "+what+".", lines)
}

// ImportProblem is the warning as a row's problem in a CSV import: the
// numbers of the lines that look like a secret and are new or changed since
// old, never their text. The person may import the rows anyway; then it is
// nil.
func ImportProblem(column, old, text string, acknowledge bool) error {
	lines := Lines(old, text)
	if len(lines) == 0 || acknowledge {
		return nil
	}
	nums := make([]string, len(lines))
	for i, n := range lines {
		nums[i] = strconv.Itoa(n)
	}
	return apperr.Invalid(column, "Lines "+strings.Join(nums, ", ")+" look like a password, a key or a token. Remove them, or import with the box checked that allows it.")
}
