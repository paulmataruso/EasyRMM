package admx

import (
	"encoding/binary"
	"errors"
	"fmt"
	"strings"
	"unicode/utf16"
)

// A Registry.pol file is the registry-policy store of a GPO (Microsoft's open specification MS-GPREG): the signature
// "PReg", a version of 1, then entries "[key;value;type;size;data]" in UTF-16 little-endian, the type and size being
// 32-bit numbers. This file is only read here; Microsoft's cmdlets are the only writers.

// PolEntry is one entry of a Registry.pol.
type PolEntry struct {
	Key   string `json:"key"`
	Value string `json:"valueName"`
	Type  uint32 `json:"type"`
	Data  []byte `json:"-"`
}

// Registry types the format carries.
const (
	RegSZ       = 1
	RegExpandSZ = 2
	RegBinary   = 3
	RegDWord    = 4
	RegMultiSZ  = 7
	RegQWord    = 11
)

// TypeName is the registry type's name as the cmdlets spell it, or "" for one they do not write.
func TypeName(t uint32) string {
	switch t {
	case RegSZ:
		return "String"
	case RegExpandSZ:
		return "ExpandString"
	case RegBinary:
		return "Binary"
	case RegDWord:
		return "DWord"
	case RegMultiSZ:
		return "MultiString"
	case RegQWord:
		return "QWord"
	}
	return ""
}

// Marker names the format reserves for deletion.
const (
	delPrefix  = "**del."
	delVals    = "**delvals."
	delValsAlt = "**deletevalues"
)

// IsDeleteMarker says whether a value name is one of the "delete this on the client" markers, and which value it names
// ("" for all values under the key).
func IsDeleteMarker(name string) (target string, ok bool) {
	l := strings.ToLower(name)
	switch {
	case strings.HasPrefix(l, delPrefix):
		return name[len(delPrefix):], true
	case l == delVals || l == delValsAlt:
		return "", true
	}
	return "", false
}

// ErrPol is a Registry.pol that does not follow the format.
var ErrPol = errors.New("not a valid Registry.pol")

const maxPolEntries = 100000

// ParsePol reads every entry of a Registry.pol. An empty file is no entries.
func ParsePol(b []byte) ([]PolEntry, error) {
	if len(b) == 0 {
		return nil, nil
	}
	if len(b) < 8 || string(b[:4]) != "PReg" || binary.LittleEndian.Uint32(b[4:8]) != 1 {
		return nil, fmt.Errorf("%w: bad header", ErrPol)
	}
	b = b[8:]
	var out []PolEntry
	pos := 0
	wch := func() (uint16, bool) {
		if pos+2 > len(b) {
			return 0, false
		}
		v := binary.LittleEndian.Uint16(b[pos:])
		pos += 2
		return v, true
	}
	expect := func(ch uint16) error {
		v, ok := wch()
		if !ok || v != ch {
			return fmt.Errorf("%w: expected %q at byte %d", ErrPol, rune(ch), pos+6)
		}
		return nil
	}
	str := func() (string, error) {
		var u []uint16
		for {
			v, ok := wch()
			if !ok {
				return "", fmt.Errorf("%w: text runs past the end", ErrPol)
			}
			if v == 0 {
				return string(utf16.Decode(u)), nil
			}
			u = append(u, v)
			if len(u) > 1<<16 {
				return "", fmt.Errorf("%w: text too long", ErrPol)
			}
		}
	}
	for pos < len(b) {
		if len(out) >= maxPolEntries {
			return nil, fmt.Errorf("%w: too many entries", ErrPol)
		}
		if err := expect('['); err != nil {
			return nil, err
		}
		key, err := str()
		if err != nil {
			return nil, err
		}
		if err = expect(';'); err != nil {
			return nil, err
		}
		val, err := str()
		if err != nil {
			return nil, err
		}
		if err = expect(';'); err != nil {
			return nil, err
		}
		if pos+4 > len(b) {
			return nil, fmt.Errorf("%w: truncated", ErrPol)
		}
		typ := binary.LittleEndian.Uint32(b[pos:])
		pos += 4
		if err = expect(';'); err != nil {
			return nil, err
		}
		if pos+4 > len(b) {
			return nil, fmt.Errorf("%w: truncated", ErrPol)
		}
		size := int(binary.LittleEndian.Uint32(b[pos:]))
		pos += 4
		if err = expect(';'); err != nil {
			return nil, err
		}
		if size < 0 || pos+size > len(b) {
			return nil, fmt.Errorf("%w: data runs past the end", ErrPol)
		}
		data := append([]byte(nil), b[pos:pos+size]...)
		pos += size
		if err = expect(']'); err != nil {
			return nil, err
		}
		out = append(out, PolEntry{Key: key, Value: val, Type: typ, Data: data})
	}
	return out, nil
}

// Text is the entry's data as text for the types that are text, a decimal number for DWord and QWord, hexadecimal for
// Binary, and the items joined by "|" for MultiString (the form the registry actions take).
func (e PolEntry) Text() string {
	switch e.Type {
	case RegSZ, RegExpandSZ:
		return utf16Text(e.Data)
	case RegMultiSZ:
		var items []string
		for _, s := range strings.Split(utf16Text(e.Data), "\x00") {
			if s != "" {
				items = append(items, s)
			}
		}
		return strings.Join(items, "|")
	case RegDWord:
		if len(e.Data) == 4 {
			return fmt.Sprint(binary.LittleEndian.Uint32(e.Data))
		}
	case RegQWord:
		if len(e.Data) == 8 {
			return fmt.Sprint(binary.LittleEndian.Uint64(e.Data))
		}
	}
	return fmt.Sprintf("%X", e.Data)
}

func utf16Text(b []byte) string {
	u := make([]uint16, 0, len(b)/2)
	for i := 0; i+1 < len(b); i += 2 {
		u = append(u, binary.LittleEndian.Uint16(b[i:]))
	}
	for len(u) > 0 && u[len(u)-1] == 0 {
		u = u[:len(u)-1]
	}
	return string(utf16.Decode(u))
}

// BuildPol writes a Registry.pol. EasyRMM never writes one into a GPO; this exists so the tests can make well-formed
// files and prove the reader against them.
func BuildPol(entries []PolEntry) []byte {
	out := []byte("PReg\x01\x00\x00\x00")
	w := func(s string) {
		for _, u := range utf16.Encode([]rune(s)) {
			out = binary.LittleEndian.AppendUint16(out, u)
		}
		out = binary.LittleEndian.AppendUint16(out, 0)
	}
	ch := func(c rune) { out = binary.LittleEndian.AppendUint16(out, uint16(c)) } //nolint:gosec // a UTF-16 unit
	for _, e := range entries {
		ch('[')
		w(e.Key)
		ch(';')
		w(e.Value)
		ch(';')
		out = binary.LittleEndian.AppendUint32(out, e.Type)
		ch(';')
		out = binary.LittleEndian.AppendUint32(out, uint32(len(e.Data))) //nolint:gosec // a value is at most a few KB
		ch(';')
		out = append(out, e.Data...)
		ch(']')
	}
	return out
}
