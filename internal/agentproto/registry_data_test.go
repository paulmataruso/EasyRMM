package agentproto

import "testing"

func TestOddLinesAndBytes(t *testing.T) {
	begin := []byte(`{"t":"begin","v":1,"op":"change","hive":"HKLM","view":"64","path":[],"rules":1,"agentVersion":"x"}`)
	if _, err := ParseRegistryLines([][]byte{begin, []byte(`{"t":"end","complete":true,"elapsedMs":1} {"t":"end"}`)}); err == nil {
		t.Error("two documents on a line were accepted")
	}
	// A lone low surrogate is not text; a pair is.
	if _, ok := decodeSZ([]byte{0x00, 0xdc, 0, 0}); ok {
		t.Error("a lone surrogate was read as text")
	}
	if _, ok := decodeMultiSZ([]byte{0x00, 0xdc, 0, 0, 0, 0}); ok {
		t.Error("a lone surrogate was read as a list")
	}
	if _, ok := RegValueBytes(RegValue{Base64: "***"}); ok {
		t.Error("bad base64 was read as bytes")
	}
	if _, ok := RegValueBytes(RegValue{Decimal: "x"}); ok {
		t.Error("a bad decimal was read as bytes")
	}
}

func TestPrepareAndVersionChecks(t *testing.T) {
	long := string(make([]byte, 16384))
	name := "v"
	base := RegistryInput{V: RegistryWriteVersion, Op: RegOpPrepare, Hive: "HKLM", View: "64", Path: []string{"a"}, Rules: 1}
	if err := base.Check(); err != nil {
		t.Fatal(err)
	}
	withName := base
	withName.ValueName = &name
	if err := withName.Check(); err != nil {
		t.Fatal(err)
	}
	change := RegistryInput{V: RegistryWriteVersion, Op: RegOpChange, Hive: "HKLM", View: "64", Path: []string{}, Rules: 1,
		Items: []RegItem{{Action: ActDeleteKey, Path: []string{}}}}
	if change.Check() == nil {
		t.Error("a change with a bad item was accepted")
	}
	for label, mutate := range map[string]func(*RegistryInput){
		"version 3":         func(in *RegistryInput) { in.V = 3 },
		"a prepare as v1":   func(in *RegistryInput) { in.V = RegistryInputVersion },
		"a long value name": func(in *RegistryInput) { in.ValueName = &long },
		"a list as v2":      func(in *RegistryInput) { in.Op = RegOpList },
		"a name on a list":  func(in *RegistryInput) { in.Op, in.V, in.ValueName = RegOpList, 1, &name },
	} {
		in := base
		mutate(&in)
		if in.Check() == nil {
			t.Errorf("%s was accepted", label)
		}
	}
}

func TestDataForRefusesTheWrongFieldForEachType(t *testing.T) {
	s, b := "a", "AA=="
	n := uint32(1)
	for name, f := range map[string]func() error{
		"multi without items":   func() error { _, err := DataFor(7, &s, nil, nil, "", nil); return err },
		"dword without number":  func() error { _, err := DataFor(4, &s, nil, nil, "", nil); return err },
		"qword without decimal": func() error { _, err := DataFor(11, nil, nil, &n, "", nil); return err },
		"binary without base64": func() error { _, err := DataFor(3, &s, nil, nil, "", nil); return err },
		"multi with a NUL":      func() error { _, err := DataFor(7, nil, []string{"a\x00"}, nil, "", nil); return err },
		"text for a number":     func() error { _, err := DataFor(1, nil, nil, &n, "", nil); return err },
		"base64 for text":       func() error { _, err := DataFor(2, nil, nil, nil, "", &b); return err },
	} {
		if f() == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}
