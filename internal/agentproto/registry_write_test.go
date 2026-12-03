package agentproto

import (
	"encoding/base64"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/registryrules"
)

func ptr[T any](v T) *T { return &v }

func TestDataForEncodesEveryEditableType(t *testing.T) {
	for _, c := range []struct {
		name  string
		typ   uint32
		text  *string
		items []string
		num   *uint32
		dec   string
		b64   *string
		want  []byte
	}{
		{"sz", registryrules.TypeSZ, ptr("hi"), nil, nil, "", nil, []byte{'h', 0, 'i', 0, 0, 0}},
		{"expand", registryrules.TypeExpandSZ, ptr(""), nil, nil, "", nil, []byte{0, 0}},
		{"multi", registryrules.TypeMultiSZ, nil, []string{"a", "b"}, nil, "", nil, []byte{'a', 0, 0, 0, 'b', 0, 0, 0, 0, 0}},
		{"empty multi", registryrules.TypeMultiSZ, nil, []string{}, nil, "", nil, []byte{0, 0, 0, 0}},
		{"dword", registryrules.TypeDWord, nil, nil, ptr(uint32(0x01020304)), "", nil, []byte{4, 3, 2, 1}},
		{"qword", registryrules.TypeQWord, nil, nil, nil, "18446744073709551615", nil, []byte{255, 255, 255, 255, 255, 255, 255, 255}},
		{"binary", registryrules.TypeBinary, nil, nil, nil, "", ptr(base64.StdEncoding.EncodeToString([]byte{1, 2})), []byte{1, 2}},
		{"empty binary", registryrules.TypeBinary, nil, nil, nil, "", ptr(""), []byte{}},
	} {
		got, err := DataFor(c.typ, c.text, c.items, c.num, c.dec, c.b64)
		if err != nil || string(got) != string(c.want) {
			t.Errorf("%s: %v %v", c.name, got, err)
		}
	}
	for name, f := range map[string]func() ([]byte, error){
		"two fields":     func() ([]byte, error) { return DataFor(1, ptr("a"), nil, ptr(uint32(1)), "", nil) },
		"none":           func() ([]byte, error) { return DataFor(1, nil, nil, nil, "", nil) },
		"wrong field":    func() ([]byte, error) { return DataFor(4, ptr("a"), nil, nil, "", nil) },
		"a NUL":          func() ([]byte, error) { return DataFor(1, ptr("a\x00"), nil, nil, "", nil) },
		"an empty item":  func() ([]byte, error) { return DataFor(7, nil, []string{""}, nil, "", nil) },
		"negative qword": func() ([]byte, error) { return DataFor(11, nil, nil, nil, "-1", nil) },
		"too big qword":  func() ([]byte, error) { return DataFor(11, nil, nil, nil, "18446744073709551616", nil) },
		"bad base64":     func() ([]byte, error) { return DataFor(3, nil, nil, nil, "", ptr("***")) },
		"a type not set": func() ([]byte, error) { return DataFor(6, nil, nil, nil, "", ptr("AA==")) },
		"too large": func() ([]byte, error) {
			return DataFor(3, nil, nil, nil, "", ptr(base64.StdEncoding.EncodeToString(make([]byte, RegMaxValueWrite+1))))
		},
		"a lone surrogate": func() ([]byte, error) { return DataFor(1, ptr("\xed\xa0\x80"), nil, nil, "", nil) },
	} {
		if _, err := f(); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestCheckDataRefusesMalformedBytes(t *testing.T) {
	for name, c := range map[string]struct {
		typ  uint32
		data []byte
	}{
		"text without a terminator": {1, []byte{'a', 0}[:1]},
		"text with a NUL inside":    {1, []byte{'a', 0, 0, 0, 'b', 0, 0, 0}},
		"a short DWORD":             {4, []byte{1, 2, 3}},
		"a short QWORD":             {11, make([]byte, 4)},
		"a list with an empty item": {7, []byte{'a', 0, 0, 0, 0, 0, 'b', 0, 0, 0, 0, 0}},
		"an unknown type":           {99, nil},
	} {
		if CheckData(c.typ, c.data) == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

func TestChangeInputRules(t *testing.T) {
	name := "x"
	item := RegItem{Action: ActSetValue, Path: []string{"SOFTWARE", "App"}, Name: &name, Type: 4, Data: base64.StdEncoding.EncodeToString([]byte{1, 0, 0, 0})}
	ok := RegistryInput{V: RegistryWriteVersion, Op: RegOpChange, Hive: "HKLM", View: "64", Path: []string{}, Rules: 1, Items: []RegItem{item}}
	if err := ok.Check(); err != nil {
		t.Fatal(err)
	}
	for name, mutate := range map[string]func(*RegistryInput){
		"the read version":       func(in *RegistryInput) { in.V = RegistryInputVersion },
		"a path on a change":     func(in *RegistryInput) { in.Path = []string{"a"} },
		"no items":               func(in *RegistryInput) { in.Items = nil },
		"too many items":         func(in *RegistryInput) { in.Items = make([]RegItem, RegMaxItems+1) },
		"items on a list":        func(in *RegistryInput) { in.Op, in.V, in.Path = RegOpList, RegistryInputVersion, []string{} },
		"a confirmed read":       func(in *RegistryInput) { in.Op, in.V, in.Items, in.ProtectedConfirmed = RegOpList, 1, nil, true },
		"a long undoes":          func(in *RegistryInput) { in.Undoes = strings.Repeat("a", 37) },
		"the write version read": func(in *RegistryInput) { in.Op, in.Items = RegOpList, nil },
	} {
		in := ok
		mutate(&in)
		if in.Check() == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	if (RegistryInput{V: RegistryWriteVersion, Op: RegOpPrepare, Hive: "HKLM", View: "64", Path: []string{"a"}, Rules: 1}).Check() != nil {
		t.Error("a prepare of a key is refused")
	}
	deleteKey := ok
	deleteKey.Items = []RegItem{{Action: ActDeleteKey, Path: []string{"SAM", "SAM"}}}
	if r := deleteKey.Refused(); r == nil {
		t.Error("a change of a refused path is not refused")
	}
	if ok.Refused() != nil {
		t.Error("an allowed change is refused")
	}
}

func TestChangeLinesParse(t *testing.T) {
	lines := [][]byte{
		[]byte(`{"t":"begin","v":1,"op":"change","hive":"HKLM","view":"64","path":[],"rules":1,"agentVersion":"x"}`),
		[]byte(`{"t":"backup","i":0,"action":"set_value","path":["a"],"name":"x","existed":true,"type":4,"size":4,"data":"AQAAAA=="}`),
		[]byte(`{"t":"outcome","i":0,"ok":true,"code":"changed","after":{"existed":true,"type":4,"size":4}}`),
		[]byte(`{"t":"end","complete":true,"elapsedMs":1}`),
	}
	res, err := ParseRegistryLines(lines)
	if err != nil || len(res.Backups) != 1 || len(res.Outcomes) != 1 || !res.Outcomes[0].OK || res.End == nil {
		t.Fatalf("%+v %v", res, err)
	}
	if _, err := ParseRegistryLines([][]byte{lines[0], []byte(`{"t":"outcome","i":0,"ok":true,"code":"x","extra":1}`)}); err == nil {
		t.Error("an unknown field in an outcome was accepted")
	}
	if _, err := ParseRegistryLines([][]byte{lines[0], []byte(`{"t":"prep","exists":true}`), []byte(`{"t":"prep","exists":true}`)}); err == nil {
		t.Error("two prep lines were accepted")
	}
}

func TestDisplayUTF16(t *testing.T) {
	if got := DisplayUTF16([]byte{'a', 0, 0, 0, 'b', 0}); got != `a\0b` {
		t.Errorf("%q", got)
	}
}
