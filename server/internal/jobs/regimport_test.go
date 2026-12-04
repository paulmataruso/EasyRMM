package jobs

import (
	"encoding/base64"
	"encoding/binary"
	"strings"
	"testing"
	"unicode/utf16"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func fileMessage(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Fields["file"]
	}
	return ""
}

func utf16le(s string, bom bool) []byte {
	var b []byte
	if bom {
		b = []byte{0xFF, 0xFE}
	}
	for _, u := range utf16.Encode([]rune(s)) {
		b = binary.LittleEndian.AppendUint16(b, u)
	}
	return b
}

const sample = `Windows Registry Editor Version 5.00

; a comment
[HKEY_LOCAL_MACHINE\SOFTWARE\Vendor\App]
@="the default"
"Name"="va\\lue \"quoted\""
"Count"=dword:0000000a
"Blob"=hex:00,01,ff
"Quad"=hex(b):01,00,00,00,00,00,00,00
"Expand"=hex(2):25,00,41,00,25,00,00,00
"List"=hex(7):61,00,00,00,62,00,00,00,\
  00,00
"None"=hex(0):01,02
"Gone"=-

[-HKEY_LOCAL_MACHINE\SOFTWARE\Vendor\Old]

[HKEY_LOCAL_MACHINE\SOFTWARE\Vendor\App\Sub]
"x"="y"
`

func TestParseRegFileReadsEveryEditableType(t *testing.T) {
	for _, raw := range [][]byte{utf16le(sample, true), []byte(sample), append([]byte{0xEF, 0xBB, 0xBF}, sample...), []byte(strings.ReplaceAll(sample, "\n", "\r\n"))} {
		plan, err := ParseRegFile(raw)
		if err != nil {
			t.Fatal(err)
		}
		if plan.Hive != "HKLM" || plan.ValuesSet != 9 || plan.ValuesDeleted != 1 || plan.KeysDeleted != 1 {
			t.Fatalf("%+v", plan)
		}
		by := map[string]agentproto.RegItem{}
		for _, it := range plan.Items {
			if it.Name != nil && it.Action == agentproto.ActSetValue && len(it.Path) == 3 {
				by[*it.Name] = it
			}
		}
		check := func(name string, typ uint32, want []byte) {
			t.Helper()
			it, ok := by[name]
			if !ok || it.Type != typ || it.Data != base64.StdEncoding.EncodeToString(want) {
				t.Errorf("%q: %+v", name, it)
			}
		}
		check("", 1, utf16le("the default\x00", false))
		check("Name", 1, utf16le("va\\lue \"quoted\"\x00", false))
		check("Count", 4, []byte{10, 0, 0, 0})
		check("Blob", 3, []byte{0, 1, 255})
		check("Quad", 11, []byte{1, 0, 0, 0, 0, 0, 0, 0})
		check("Expand", 2, utf16le("%A%\x00", false))
		check("List", 7, utf16le("a\x00b\x00\x00", false))
		check("None", 0, []byte{1, 2})
		// Every key on the way to a value is made when missing, once each; keys and a missing value are "ensure".
		var creates []string
		for _, it := range plan.Items {
			if it.Action == agentproto.ActCreateKey {
				if !it.Ensure {
					t.Errorf("a key made without ensure: %+v", it)
				}
				creates = append(creates, strings.Join(it.Path, `\`))
			}
		}
		if strings.Join(creates, "|") != `SOFTWARE|SOFTWARE\Vendor|SOFTWARE\Vendor\App|SOFTWARE\Vendor\App\Sub` || plan.KeysEnsured != 4 {
			t.Errorf("keys made: %v", creates)
		}
		if plan.Items[len(plan.Items)-1].Ensure || plan.Rows[0].Line == 0 {
			t.Errorf("rows and lines: %+v", plan.Rows[0])
		}
	}
}

func TestParseRegFileRefusesWhatItCannotImport(t *testing.T) {
	head := "Windows Registry Editor Version 5.00\n\n"
	for name, c := range map[string]struct{ file, want string }{
		"no header":          {"[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n", "starts with"},
		"empty":              {"", "empty"},
		"a link":             {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"l\"=hex(6):01\n", "Line 4: REG_LINK"},
		"a resource list":    {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"l\"=hex(8):01\n", "Line 4: type 8"},
		"a big-endian dword": {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"l\"=hex(5):01\n", "Line 4: type 5"},
		"current user":       {head + "[HKEY_CURRENT_USER\\Software\\A]\n", "Line 3: HKEY_CURRENT_USER"},
		"two hives":          {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n[HKEY_USERS\\S-1-5-18\\A]\n", "Line 4: one import changes one hive"},
		"a value first":      {head + "\"a\"=dword:00000001\n", "before any key"},
		"a bad dword":        {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=dword:1\n", "8 hex digits"},
		"a bad hex byte":     {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=hex:zz\n", "not a hex byte"},
		"bad text":           {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=\"x\\q\"\n", "not a valid quoted string"},
		"a bad type":         {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=hex(zz):01\n", "N in hex"},
		"a short qword":      {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=hex(b):01\n", "REG_QWORD is 8 bytes"},
		"an odd text type":   {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=hex(1):61\n", "Line 4"},
		"a bad key":          {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A\n", "[HKEY_"},
		"not a key":          {head + "[Nowhere\\A]\n", "not a registry key"},
		"not a value":        {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\nwhat\n", "not a value"},
		"no changes":         {head + "; nothing\n", "changes nothing"},
		"a dot key":          {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\..]\n", "not a registry key"},
		"REGEDIT4 non-ASCII": {"REGEDIT4\n\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\é]\n", "ASCII"},
		"a NUL":              {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\x00\"=dword:00000001\n", "NUL"},
		"big-endian":         {"\xFE\xFF\x00W", "big-endian"},
		"an odd UTF-16":      {"\xFF\xFEW", "UTF-16"},
		"not text":           {head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=\"\xff\"\n", "not valid text"},
	} {
		_, err := ParseRegFile([]byte(c.file))
		if msg := fileMessage(err); !strings.Contains(msg, c.want) {
			t.Errorf("%s: %q, want %q", name, msg, c.want)
		}
	}
	// A REGEDIT4 file that is ASCII is read.
	if _, err := ParseRegFile([]byte("REGEDIT4\n\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"a\"=dword:00000001\n")); err != nil {
		t.Errorf("REGEDIT4: %v", err)
	}
	// Bounds: size and number of operations.
	if _, err := ParseRegFile(make([]byte, MaxImportBytes+1)); !strings.Contains(fileMessage(err), "larger than 256 KiB") {
		t.Errorf("size: %v", err)
	}
	var many strings.Builder
	many.WriteString(head + "[HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n")
	for i := 0; i < MaxImportOps; i++ {
		many.WriteString("\"v" + strings.Repeat("x", i%5) + string(rune('a'+i%26)) + string(rune('a'+i/26%26)) + string(rune('a'+i/676)) + "\"=dword:00000001\n")
	}
	if _, err := ParseRegFile([]byte(many.String())); !strings.Contains(fileMessage(err), "more than 2000 operations") {
		t.Errorf("operations: %v", err)
	}
}

func TestValuesUnderADeletedKeyAreIgnored(t *testing.T) {
	plan, err := ParseRegFile([]byte("Windows Registry Editor Version 5.00\n[-HKEY_LOCAL_MACHINE\\SOFTWARE\\A]\n\"x\"=\"y\"\n[HKEY_LOCAL_MACHINE\\SOFTWARE\\B]\n\"z\"=dword:00000002\n"))
	if err != nil || plan.KeysDeleted != 1 || plan.ValuesSet != 1 {
		t.Fatalf("%+v %v", plan, err)
	}
}
