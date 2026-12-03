package jobs

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf16"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/registryrules"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// Importing a .reg file (ADR-0067, Import): the server parses the file into
// the change items the agent makes, one at a time, each backed up. A file of
// at most 256 KiB, UTF-16LE with a byte order mark or UTF-8 (REGEDIT4 only
// when it is ASCII), with at most 2,000 operations. Every path goes through
// the same rules as any change. Types: the six the editor writes and REG_NONE
// (hex(0), which file associations use); REG_LINK and every other type are
// refused, naming the line.

// Limits of an import.
const (
	MaxImportBytes = 256 << 10
	MaxImportOps   = agentproto.RegMaxItems
)

// ImportRow is one operation of an import, as the preview shows it.
type ImportRow struct {
	Line   int      `json:"line"`
	Action string   `json:"action"`
	Path   []string `json:"path"`
	Name   *string  `json:"name,omitempty"`
	Type   uint32   `json:"type,omitempty"`
	Size   int      `json:"size,omitempty"`
	// Ensure is a key made only if it is missing, or a delete that is fine
	// when there is nothing to delete.
	Ensure bool `json:"ensure,omitempty"`
}

// ImportPlan is a parsed file.
type ImportPlan struct {
	Hive  string
	Items []agentproto.RegItem
	Rows  []ImportRow
	// Counts by what the operations do.
	KeysEnsured, KeysDeleted, ValuesSet, ValuesDeleted int
}

type regLine struct {
	n    int
	text string
}

func importErr(line int, format string, a ...any) error {
	return apperr.Invalid("file", fmt.Sprintf("Line %d: %s", line, fmt.Sprintf(format, a...)))
}

// decodeRegBytes reads the file's text: UTF-16LE with a byte order mark, or
// UTF-8 (with or without one).
func decodeRegBytes(b []byte) (string, error) {
	if len(b) > MaxImportBytes {
		return "", apperr.Invalid("file", fmt.Sprintf("The file is larger than %d KiB.", MaxImportBytes>>10))
	}
	switch {
	case len(b) >= 2 && b[0] == 0xFF && b[1] == 0xFE:
		b = b[2:]
		if len(b)%2 != 0 {
			return "", apperr.Invalid("file", "The file is not valid UTF-16.")
		}
		u := make([]uint16, len(b)/2)
		for i := range u {
			u[i] = binary.LittleEndian.Uint16(b[2*i:])
		}
		return string(utf16.Decode(u)), nil
	case len(b) >= 2 && b[0] == 0xFE && b[1] == 0xFF:
		return "", apperr.Invalid("file", "The file is UTF-16 big-endian. Save it as UTF-16 little-endian or UTF-8.")
	case len(b) >= 3 && b[0] == 0xEF && b[1] == 0xBB && b[2] == 0xBF:
		b = b[3:]
	}
	return string(b), nil
}

// joinLines splits the text into logical lines: a line that ends with a
// backslash continues on the next, as .reg files wrap long hex values.
func joinLines(text string) []regLine {
	var out []regLine
	raw := strings.Split(strings.ReplaceAll(text, "\r\n", "\n"), "\n")
	for i := 0; i < len(raw); i++ {
		start := i + 1
		l := strings.TrimRight(raw[i], "\r")
		for strings.HasSuffix(l, `\`) && strings.Contains(l, "hex") && i+1 < len(raw) {
			i++
			l = strings.TrimSuffix(l, `\`) + strings.TrimSpace(strings.TrimRight(raw[i], "\r"))
		}
		out = append(out, regLine{start, l})
	}
	return out
}

// regString reads a quoted .reg string: backslash and quote are escaped.
func regString(s string) (string, bool) {
	if len(s) < 2 || s[0] != '"' || s[len(s)-1] != '"' {
		return "", false
	}
	s = s[1 : len(s)-1]
	var b strings.Builder
	for i := 0; i < len(s); i++ {
		if s[i] == '\\' {
			i++
			if i >= len(s) || (s[i] != '\\' && s[i] != '"') {
				return "", false
			}
		} else if s[i] == '"' {
			return "", false
		}
		b.WriteByte(s[i])
	}
	return b.String(), true
}

// splitValueLine splits `"name"=data` or `@=data` at the equals sign that
// ends the name.
func splitValueLine(l string) (name *string, data string, ok bool) {
	if strings.HasPrefix(l, "@=") {
		n := ""
		return &n, strings.TrimSpace(l[2:]), true
	}
	if !strings.HasPrefix(l, `"`) {
		return nil, "", false
	}
	for i := 1; i < len(l); i++ {
		switch l[i] {
		case '\\':
			i++
		case '"':
			n, ok := regString(l[:i+1])
			rest := strings.TrimSpace(l[i+1:])
			if !ok || !strings.HasPrefix(rest, "=") {
				return nil, "", false
			}
			return &n, strings.TrimSpace(rest[1:]), true
		}
	}
	return nil, "", false
}

func utf16Bytes(s string) []byte {
	u := utf16.Encode([]rune(s))
	b := make([]byte, 2*len(u))
	for i, c := range u {
		binary.LittleEndian.PutUint16(b[2*i:], c)
	}
	return b
}

// regData reads a value's data: a string, dword:, hex: or hex(N):.
func regData(line int, d string) (typ uint32, data []byte, err error) {
	switch {
	case strings.HasPrefix(d, `"`):
		s, ok := regString(d)
		if !ok {
			return 0, nil, importErr(line, "the text is not a valid quoted string.")
		}
		return registryrules.TypeSZ, utf16Bytes(s + "\x00"), nil
	case strings.HasPrefix(strings.ToLower(d), "dword:"):
		h := strings.TrimSpace(d[len("dword:"):])
		if len(h) != 8 {
			return 0, nil, importErr(line, "a dword is 8 hex digits.")
		}
		n, perr := strconv.ParseUint(h, 16, 32)
		if perr != nil {
			return 0, nil, importErr(line, "a dword is 8 hex digits.")
		}
		return registryrules.TypeDWord, binary.LittleEndian.AppendUint32(nil, uint32(n)), nil
	case strings.HasPrefix(strings.ToLower(d), "hex"):
		rest := d[3:]
		t := uint32(registryrules.TypeBinary)
		if strings.HasPrefix(rest, "(") {
			end := strings.Index(rest, "):")
			if end < 0 {
				return 0, nil, importErr(line, "the type of a hex value is written hex(N):.")
			}
			n, perr := strconv.ParseUint(rest[1:end], 16, 32)
			if perr != nil {
				return 0, nil, importErr(line, "the type of a hex value is written hex(N): with N in hex.")
			}
			t, rest = uint32(n), rest[end+2:]
		} else if strings.HasPrefix(rest, ":") {
			rest = rest[1:]
		} else {
			return 0, nil, importErr(line, "that is not a value the editor reads.")
		}
		switch t {
		case registryrules.TypeSZ, registryrules.TypeExpandSZ, registryrules.TypeMultiSZ, registryrules.TypeDWord, registryrules.TypeQWord, registryrules.TypeBinary, registryrules.TypeNone:
		case registryrules.TypeLink:
			return 0, nil, importErr(line, "REG_LINK is not imported: a registry link is never written.")
		default:
			return 0, nil, importErr(line, "type %d is not one the editor writes.", t)
		}
		var data []byte
		for _, part := range strings.Split(rest, ",") {
			part = strings.TrimSpace(part)
			if part == "" {
				continue
			}
			v, perr := strconv.ParseUint(part, 16, 8)
			if perr != nil || len(part) > 2 {
				return 0, nil, importErr(line, "%q is not a hex byte.", part)
			}
			data = append(data, byte(v))
		}
		if cerr := agentproto.CheckData(t, data); cerr != nil {
			return 0, nil, importErr(line, "%v.", cerr)
		}
		return t, data, nil
	}
	return 0, nil, importErr(line, "that is not a value the editor reads.")
}

// ParseRegFile parses a .reg file into the items of one change.
func ParseRegFile(b []byte) (*ImportPlan, error) {
	text, err := regText(b)
	if err != nil {
		return nil, err
	}
	lines := joinLines(text)
	plan := &ImportPlan{}
	var (
		header          bool
		cur             []string
		curHive         registryrules.Hive
		inKey, deleting bool
		ensuredKeys     = map[string]bool{}
	)
	add := func(l regLine, it agentproto.RegItem, row ImportRow) error {
		if len(plan.Items) >= MaxImportOps {
			return apperr.Invalid("file", fmt.Sprintf("The file holds more than %d operations: split it.", MaxImportOps))
		}
		it.Path = nonNilPath(it.Path)
		row.Line, row.Path = l.n, it.Path
		plan.Items = append(plan.Items, it)
		plan.Rows = append(plan.Rows, row)
		return nil
	}
	for _, l := range lines {
		t := strings.TrimSpace(l.text)
		if t == "" || strings.HasPrefix(t, ";") {
			continue
		}
		if !header {
			if t != "Windows Registry Editor Version 5.00" && t != "REGEDIT4" {
				return nil, importErr(l.n, "a .reg file starts with “Windows Registry Editor Version 5.00” (or REGEDIT4).")
			}
			header = true
			continue
		}
		if strings.HasPrefix(t, "[") {
			if !strings.HasSuffix(t, "]") {
				return nil, importErr(l.n, "a key is written [HKEY_…\\path].")
			}
			path := t[1 : len(t)-1]
			deleting = strings.HasPrefix(path, "-")
			path = strings.TrimPrefix(path, "-")
			h, names, perr := registryrules.ParseText(path)
			switch {
			case errors.Is(perr, registryrules.ErrCurrentUser):
				return nil, importErr(l.n, "HKEY_CURRENT_USER belongs to a user: use a path under HKEY_USERS.")
			case perr != nil || len(names) == 0:
				return nil, importErr(l.n, "that is not a registry key.")
			}
			if curHive != "" && h != curHive {
				return nil, importErr(l.n, "one import changes one hive; this file also names %s.", h)
			}
			curHive, cur, inKey = h, names, true
			plan.Hive = string(h)
			if deleting {
				if err := add(l, agentproto.RegItem{Action: agentproto.ActDeleteKey, Path: names, Ensure: true}, ImportRow{Action: agentproto.ActDeleteKey, Ensure: true}); err != nil {
					return nil, err
				}
				plan.KeysDeleted++
				inKey = false // values under a deleted key are not read
				continue
			}
			// Every key on the way is made if it is missing.
			for i := 1; i <= len(names); i++ {
				k := strings.ToLower(strings.Join(names[:i], "\\"))
				if ensuredKeys[k] {
					continue
				}
				ensuredKeys[k] = true
				if err := add(l, agentproto.RegItem{Action: agentproto.ActCreateKey, Path: names[:i], Ensure: true}, ImportRow{Action: agentproto.ActCreateKey, Ensure: true}); err != nil {
					return nil, err
				}
				plan.KeysEnsured++
			}
			continue
		}
		if !inKey {
			if deleting {
				continue
			}
			return nil, importErr(l.n, "a value comes before any key.")
		}
		name, data, ok := splitValueLine(t)
		if !ok {
			return nil, importErr(l.n, "that is not a value: write \"name\"=data or @=data.")
		}
		if verr := registryrules.ValidateValueName(*name); verr != nil {
			return nil, importErr(l.n, "the value name is not valid: %v.", verr)
		}
		if data == "-" {
			if err := add(l, agentproto.RegItem{Action: agentproto.ActDeleteValue, Path: cur, Name: name, Ensure: true}, ImportRow{Action: agentproto.ActDeleteValue, Name: name, Ensure: true}); err != nil {
				return nil, err
			}
			plan.ValuesDeleted++
			continue
		}
		typ, raw, err := regData(l.n, data)
		if err != nil {
			return nil, err
		}
		if err := add(l, agentproto.RegItem{Action: agentproto.ActSetValue, Path: cur, Name: name, Type: typ, Data: base64.StdEncoding.EncodeToString(raw)},
			ImportRow{Action: agentproto.ActSetValue, Name: name, Type: typ, Size: len(raw)}); err != nil {
			return nil, err
		}
		plan.ValuesSet++
	}
	if !header {
		return nil, apperr.Invalid("file", "The file is empty.")
	}
	if len(plan.Items) == 0 {
		return nil, apperr.Invalid("file", "The file changes nothing.")
	}
	for _, it := range plan.Items {
		if err := it.Check(); err != nil {
			return nil, apperr.Invalid("file", strings.TrimPrefix(err.Error(), "agentproto: the registry input is not valid: "))
		}
	}
	return plan, nil
}

func nonNilPath(p []string) []string {
	if p == nil {
		return []string{}
	}
	return p
}

// regText decodes the file and checks REGEDIT4 files are ASCII.
func regText(b []byte) (string, error) {
	text, err := decodeRegBytes(b)
	if err != nil {
		return "", err
	}
	if !utf8.ValidString(text) {
		return "", apperr.Invalid("file", "The file is not valid text. Save it as UTF-16 or UTF-8.")
	}
	if first := firstLine(text); first == "REGEDIT4" {
		for i := 0; i < len(text); i++ {
			if text[i] >= 0x80 {
				return "", apperr.Invalid("file", "A REGEDIT4 file must be ASCII; save it as Version 5.00 in UTF-16 or UTF-8.")
			}
		}
	}
	if strings.ContainsRune(text, 0) {
		return "", apperr.Invalid("file", "The file holds a NUL character.")
	}
	return text, nil
}

func firstLine(text string) string {
	for _, l := range strings.Split(text, "\n") {
		if t := strings.TrimSpace(l); t != "" && !strings.HasPrefix(t, ";") {
			return t
		}
	}
	return ""
}
