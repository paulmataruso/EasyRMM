package agentproto

import (
	"encoding/base64"
	"encoding/binary"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"unicode/utf8"

	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

// DataFor encodes a typed value into the registry's raw bytes: text for
// REG_SZ and REG_EXPAND_SZ, items for REG_MULTI_SZ, a number for REG_DWORD, a
// decimal string for REG_QWORD, and base64 for REG_BINARY. Exactly one field,
// the type's own, may be given.
func DataFor(typ uint32, text *string, items []string, number *uint32, decimal string, b64 *string) ([]byte, error) {
	given := 0
	for _, g := range []bool{text != nil, items != nil, number != nil, decimal != "", b64 != nil} {
		if g {
			given++
		}
	}
	if given != 1 {
		return nil, errors.New("give the value in the one field of its type")
	}
	var data []byte
	switch typ {
	case registryrules.TypeSZ, registryrules.TypeExpandSZ:
		if text == nil {
			return nil, errors.New("text is the field of this type")
		}
		if !utf8.ValidString(*text) || strings.ContainsRune(*text, 0) {
			return nil, errors.New("text holds no NUL")
		}
		data = encodeUTF16(*text + "\x00")
	case registryrules.TypeMultiSZ:
		if items == nil {
			return nil, errors.New("items is the field of this type")
		}
		var b strings.Builder
		for _, it := range items {
			if it == "" || !utf8.ValidString(it) || strings.ContainsRune(it, 0) {
				return nil, errors.New("a list holds no empty item and no NUL")
			}
			b.WriteString(it + "\x00")
		}
		b.WriteString("\x00")
		data = encodeUTF16(b.String())
		if len(items) == 0 {
			data = encodeUTF16("\x00\x00")
		}
	case registryrules.TypeDWord:
		if number == nil {
			return nil, errors.New("number is the field of this type")
		}
		data = binary.LittleEndian.AppendUint32(nil, *number)
	case registryrules.TypeQWord:
		if decimal == "" {
			return nil, errors.New("decimal is the field of this type")
		}
		n, err := strconv.ParseUint(decimal, 10, 64)
		if err != nil {
			return nil, errors.New("a REG_QWORD is a whole number from 0 to 18446744073709551615")
		}
		data = binary.LittleEndian.AppendUint64(nil, n)
	case registryrules.TypeBinary:
		if b64 == nil {
			return nil, errors.New("base64 is the field of this type")
		}
		b, err := base64.StdEncoding.DecodeString(*b64)
		if err != nil {
			return nil, errors.New("binary data is base64")
		}
		data = b
	default:
		return nil, fmt.Errorf("type %d is not one the editor writes", typ)
	}
	return data, CheckData(typ, data)
}
