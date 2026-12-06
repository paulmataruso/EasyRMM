package hvaccess

import (
	"errors"
	"unicode/utf16"
	"unicode/utf8"
)

// Secret is a password, key or token held in memory. It decodes from a JSON string straight into bytes (never through a
// string), prints and marshals as "***", and is zeroed with Zero once used (plan section 4.3).
type Secret []byte

// String returns "***".
func (Secret) String() string { return "***" }

// GoString returns "***", so %#v does not print the value.
func (Secret) GoString() string { return "***" }

// MarshalJSON writes "***": a secret is never written to a log, a row or a result by accident. The sealed job parameter
// that carries one to the agent is built from Reveal.
func (Secret) MarshalJSON() ([]byte, error) { return []byte(`"***"`), nil }

// Reveal returns the bytes. The caller zeroes them or the Secret when done.
func (s Secret) Reveal() []byte { return s }

// Zero overwrites the bytes.
func (s Secret) Zero() {
	for i := range s {
		s[i] = 0
	}
}

var errBadSecret = errors.New("a secret is a JSON string")

// UnmarshalJSON reads a JSON string into the receiver's bytes. null leaves it empty.
func (s *Secret) UnmarshalJSON(data []byte) error {
	if string(data) == "null" {
		*s = nil
		return nil
	}
	if len(data) < 2 || data[0] != '"' || data[len(data)-1] != '"' {
		return errBadSecret
	}
	in := data[1 : len(data)-1]
	out := make([]byte, 0, len(in))
	for i := 0; i < len(in); i++ {
		c := in[i]
		if c != '\\' {
			out = append(out, c)
			continue
		}
		i++
		if i >= len(in) {
			return errBadSecret
		}
		switch in[i] {
		case '"', '\\', '/':
			out = append(out, in[i])
		case 'b':
			out = append(out, '\b')
		case 'f':
			out = append(out, '\f')
		case 'n':
			out = append(out, '\n')
		case 'r':
			out = append(out, '\r')
		case 't':
			out = append(out, '\t')
		case 'u':
			r, ok := hex4(in[i+1:])
			if !ok {
				return errBadSecret
			}
			i += 4
			if utf16.IsSurrogate(r) {
				r = pairedRune(r, in[i+1:], &i)
			}
			out = utf8.AppendRune(out, r)
		default:
			return errBadSecret
		}
	}
	*s = out
	return nil
}

// pairedRune joins a high surrogate with the \uXXXX that follows it, advancing i past it; a lone surrogate becomes U+FFFD.
func pairedRune(r rune, rest []byte, i *int) rune {
	if len(rest) >= 6 && rest[0] == '\\' && rest[1] == 'u' {
		if r2, ok := hex4(rest[2:]); ok {
			if d := utf16.DecodeRune(r, r2); d != utf8.RuneError {
				*i += 6
				return d
			}
		}
	}
	return utf8.RuneError
}

func hex4(b []byte) (rune, bool) {
	if len(b) < 4 {
		return 0, false
	}
	var r rune
	for _, c := range b[:4] {
		r <<= 4
		switch {
		case c >= '0' && c <= '9':
			r |= rune(c - '0')
		case c >= 'a' && c <= 'f':
			r |= rune(c-'a') + 10
		case c >= 'A' && c <= 'F':
			r |= rune(c-'A') + 10
		default:
			return 0, false
		}
	}
	return r, true
}
