// Package secedit reads and writes the files of a GPO's Security Settings and scripts: GptTmpl.inf (account and Kerberos policy,
// user rights, security options, restricted groups, services, registry and file permissions), audit.csv (advanced audit policy)
// and scripts.ini / psscripts.ini (ADR-0083 section 4). It works on bytes: a GPO's files are read from a backup the controller made
// with Backup-GPO, edited here as typed changes, and put back by Import-GPO. It never writes SYSVOL.
package secedit

import (
	"bytes"
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"unicode/utf16"
	"unicode/utf8"
)

// Encoding is how a file's text is stored. Windows writes GptTmpl.inf and scripts.ini as UTF-16 with a byte order mark.
type Encoding int

// The encodings a GPO's INI files use.
const (
	UTF16LE Encoding = iota // with a BOM
	UTF8BOM
	UTF8
)

// MaxFile is the largest file this package reads.
const MaxFile = 1 << 20

// Line is one line of a section. Raw is kept as read, so a line nobody edits is written back unchanged.
type Line struct {
	Raw   string
	Key   string
	Value string
	KV    bool
}

// Section is a "[Name]" and its lines.
type Section struct {
	Name  string
	Lines []Line
}

// INF is an INI-style file: sections of "key = value" lines (and, in some sections, lines that are not pairs).
type INF struct {
	Enc      Encoding
	Preamble []string
	Sections []*Section
}

// ErrFormat is a file that is not text of the expected form.
var ErrFormat = errors.New("not a valid settings file")

// Decode turns file bytes into text and says which encoding they had.
func Decode(b []byte) (string, Encoding, error) {
	if len(b) > MaxFile {
		return "", 0, fmt.Errorf("%w: too large", ErrFormat)
	}
	switch {
	case bytes.HasPrefix(b, []byte{0xFF, 0xFE}):
		b = b[2:]
		if len(b)%2 != 0 {
			return "", 0, fmt.Errorf("%w: odd length", ErrFormat)
		}
		u := make([]uint16, len(b)/2)
		for i := range u {
			u[i] = binary.LittleEndian.Uint16(b[2*i:])
		}
		return string(utf16.Decode(u)), UTF16LE, nil
	case bytes.HasPrefix(b, []byte{0xEF, 0xBB, 0xBF}):
		if !utf8.Valid(b[3:]) {
			return "", 0, fmt.Errorf("%w: not UTF-8", ErrFormat)
		}
		return string(b[3:]), UTF8BOM, nil
	}
	if !utf8.Valid(b) {
		return "", 0, fmt.Errorf("%w: not UTF-8", ErrFormat)
	}
	return string(b), UTF8, nil
}

// Encode turns text into file bytes in the given encoding.
func Encode(s string, enc Encoding) []byte {
	switch enc {
	case UTF16LE:
		out := []byte{0xFF, 0xFE}
		for _, u := range utf16.Encode([]rune(s)) {
			out = binary.LittleEndian.AppendUint16(out, u)
		}
		return out
	case UTF8BOM:
		return append([]byte{0xEF, 0xBB, 0xBF}, s...)
	}
	return []byte(s)
}

func splitLines(s string) []string {
	s = strings.ReplaceAll(strings.ReplaceAll(s, "\r\n", "\n"), "\r", "\n")
	s = strings.TrimRight(s, "\n")
	if s == "" {
		return nil
	}
	return strings.Split(s, "\n")
}

// ParseINF reads an INI-style file. A line before the first section is kept as the preamble. An empty file is an empty INF.
func ParseINF(b []byte) (*INF, error) {
	text, enc, err := Decode(b)
	if err != nil {
		return nil, err
	}
	f := &INF{Enc: enc}
	var cur *Section
	for _, raw := range splitLines(text) {
		t := strings.TrimSpace(raw)
		if strings.HasPrefix(t, "[") && strings.HasSuffix(t, "]") && len(t) > 2 {
			cur = &Section{Name: t[1 : len(t)-1]}
			f.Sections = append(f.Sections, cur)
			continue
		}
		if cur == nil {
			f.Preamble = append(f.Preamble, raw)
			continue
		}
		l := Line{Raw: raw}
		if !strings.HasPrefix(t, ";") {
			if k, v, ok := strings.Cut(t, "="); ok && !strings.HasPrefix(t, `"`) {
				l.Key, l.Value, l.KV = strings.TrimSpace(k), strings.TrimSpace(v), true
			}
		}
		cur.Lines = append(cur.Lines, l)
	}
	return f, nil
}

// NewINF is an empty settings file in Windows' own layout and encoding.
func NewINF() *INF {
	f := &INF{Enc: UTF16LE}
	f.section("Unicode", true).Lines = []Line{{Raw: "Unicode=yes", Key: "Unicode", Value: "yes", KV: true}}
	f.section("Version", true).Lines = []Line{{Raw: `signature="$CHICAGO$"`}, {Raw: "Revision=1", Key: "Revision", Value: "1", KV: true}}
	return f
}

func kv(k, v string) Line { return Line{Raw: k + " = " + v, Key: k, Value: v, KV: true} }

// Text is the file as text, with Windows line endings.
func (f *INF) Text() string {
	var sb strings.Builder
	for _, p := range f.Preamble {
		sb.WriteString(p + "\r\n")
	}
	for _, s := range f.Sections {
		sb.WriteString("[" + s.Name + "]\r\n")
		for _, l := range s.Lines {
			sb.WriteString(l.Raw + "\r\n")
		}
	}
	return sb.String()
}

// Bytes is the file as stored.
func (f *INF) Bytes() []byte { return Encode(f.Text(), f.Enc) }

func (f *INF) section(name string, create bool) *Section {
	for _, s := range f.Sections {
		if strings.EqualFold(s.Name, name) {
			return s
		}
	}
	if !create {
		return nil
	}
	s := &Section{Name: name}
	f.Sections = append(f.Sections, s)
	return s
}

// Get returns the value of a key (compared without regard to case).
func (f *INF) Get(section, key string) (string, bool) {
	s := f.section(section, false)
	if s == nil {
		return "", false
	}
	for _, l := range s.Lines {
		if l.KV && strings.EqualFold(l.Key, key) {
			return l.Value, true
		}
	}
	return "", false
}

// Set changes a key where it is, or adds it at the end of its section, which is made if it is missing.
func (f *INF) Set(section, key, value string) {
	s := f.section(section, true)
	for i, l := range s.Lines {
		if l.KV && strings.EqualFold(l.Key, key) {
			s.Lines[i] = kv(l.Key, value)
			return
		}
	}
	s.Lines = append(s.Lines, kv(key, value))
}

// Delete removes a key, and says whether it was there. An emptied section is removed.
func (f *INF) Delete(section, key string) bool {
	s := f.section(section, false)
	if s == nil {
		return false
	}
	for i, l := range s.Lines {
		if l.KV && strings.EqualFold(l.Key, key) {
			s.Lines = append(s.Lines[:i], s.Lines[i+1:]...)
			f.dropEmpty(s)
			return true
		}
	}
	return false
}

func (f *INF) dropEmpty(s *Section) {
	if len(s.Lines) > 0 {
		return
	}
	for i, x := range f.Sections {
		if x == s {
			f.Sections = append(f.Sections[:i], f.Sections[i+1:]...)
			return
		}
	}
}

// Lines returns a section's raw lines (those that are not key = value pairs are in service and permission lists).
func (f *INF) Lines(section string) []Line {
	if s := f.section(section, false); s != nil {
		return s.Lines
	}
	return nil
}

// SetLines replaces a section's lines wholesale; none removes the section.
func (f *INF) SetLines(section string, lines []Line) {
	if len(lines) == 0 {
		if s := f.section(section, false); s != nil {
			s.Lines = nil
			f.dropEmpty(s)
		}
		return
	}
	f.section(section, true).Lines = lines
}

// RawLine makes a line that is written as given.
func RawLine(s string) Line { return Line{Raw: s} }
