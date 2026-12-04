package gpp

import (
	"strings"
	"testing"
)

// A Drives.xml in the layout of the specification (MS-GPPREF): one item with a group filter, one that is disabled, one inside a folder
// collection. Written for this test from the specification; it is not a recording from a domain.
const drives = `<?xml version="1.0" encoding="utf-8"?>` + "\r\n" +
	`<Drives clsid="{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}">` +
	`<Drive clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="H:" status="H:" image="2" changed="2020-01-02 03:04:05" uid="{AAAAAAAA-0000-4000-8000-000000000001}">` +
	`<Properties action="U" thisDrive="NOCHANGE" allDrives="NOCHANGE" userName="" path="\\srv\home$\%USERNAME%" label="Home &amp; Docs" persistent="1" useLetter="1" letter="H"/>` +
	`<Filters><FilterGroup bool="AND" not="0" name="CORP\Staff" sid="S-1-5-21-1-2-3-1105" userContext="1" primaryGroup="0" localGroup="0"/>` +
	`<FilterCollection bool="OR" not="0"><FilterComputer bool="AND" not="1" type="NETBIOS" name="KIOSK1"/></FilterCollection></Filters></Drive>` +
	`<Drive clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="S:" status="S:" image="2" changed="2020-01-02 03:04:05" uid="{AAAAAAAA-0000-4000-8000-000000000002}" disabled="1">` +
	`<Properties action="C" path="\\srv\shared" letter="S"/></Drive>` +
	`<Collection clsid="{53B8F898-C6DF-4d8a-BF9B-2A4D5F9C3DCC}" name="Finance">` +
	`<Drive clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="F:" uid="{AAAAAAAA-0000-4000-8000-000000000003}"><Properties action="R" path="\\srv\fin" letter="F" cpassword="abc"/></Drive></Collection>` +
	`</Drives>` + "\r\n"

func TestParseWriteRoundTrip(t *testing.T) {
	f, err := Parse([]byte(drives))
	if err != nil {
		t.Fatal(err)
	}
	if got := string(f.Bytes()); got != drives {
		t.Errorf("the file does not round trip:\n%s\nwant\n%s", got, drives)
	}
	f2, err := Parse(append([]byte{0xEF, 0xBB, 0xBF}, drives...))
	if err != nil || len(f2.Items()) != 3 {
		t.Errorf("a byte order mark: %v", err)
	}
	for name, b := range map[string][]byte{
		"empty": nil, "not xml": []byte("hello"), "two roots": []byte("<a/><b/>"), "bad utf8": {'<', 'a', '>', 0xFF, '<', '/', 'a', '>'}, "too big": make([]byte, MaxFile+1),
		"deep": []byte(strings.Repeat("<a>", MaxDepth+2) + strings.Repeat("</a>", MaxDepth+2)),
	} {
		if _, err := Parse(b); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
}

func TestItems(t *testing.T) {
	f, _ := Parse([]byte(drives))
	items := f.Items()
	if len(items) != 3 {
		t.Fatalf("%d items", len(items))
	}
	h := items[0]
	if h.UID != "{AAAAAAAA-0000-4000-8000-000000000001}" || h.Name != "H:" || h.Kind != "Drive" || h.Action != "U" || h.Disabled || h.Secret || h.Collection != "" {
		t.Errorf("%+v", h)
	}
	if len(h.Filters) != 2 || h.Filters[0].Kind != "FilterGroup" || h.Filters[0].Bool != "AND" || h.Filters[0].Not || len(h.Filters[1].Children) != 1 || !h.Filters[1].Children[0].Not {
		t.Errorf("filters %+v", h.Filters)
	}
	if v := func() string {
		for _, a := range h.Props {
			if a.Name == "label" {
				return a.Value
			}
		}
		return ""
	}(); v != "Home & Docs" {
		t.Errorf("an escaped attribute: %q", v)
	}
	if !items[1].Disabled || items[1].Action != "C" {
		t.Errorf("%+v", items[1])
	}
	if !items[2].Secret || items[2].Collection != "Finance" {
		t.Errorf("a stored password is flagged and its folder named: %+v", items[2])
	}
}

func TestUpdateKeepsWhatItIsNotTold(t *testing.T) {
	Stamp = func() string { return "2026-12-03 10:00:00" }
	defer func() { Stamp = func() string { return "" } }()
	f, _ := Parse([]byte(drives))
	uid := "{AAAAAAAA-0000-4000-8000-000000000001}"
	off := true
	if err := f.Update(uid, "Home drive", []Attr{{"label", "Home"}, {"newAttr", "x"}}, []string{"userName"}, &off, nil); err != nil {
		t.Fatal(err)
	}
	it := f.Items()[0]
	if it.Name != "Home drive" || !it.Disabled || len(it.Filters) != 2 {
		t.Errorf("%+v", it)
	}
	has := map[string]string{}
	for _, a := range it.Props {
		has[a.Name] = a.Value
	}
	if has["label"] != "Home" || has["newAttr"] != "x" || has["path"] != `\\srv\home$\%USERNAME%` || has["letter"] != "H" {
		t.Errorf("props %v", has)
	}
	if _, ok := has["userName"]; ok {
		t.Error("an unset attribute stayed")
	}
	if !strings.Contains(string(f.Bytes()), `changed="2026-12-03 10:00:00"`) {
		t.Error("the changed time was not set")
	}
	filters := []Filter{{Kind: "FilterOrgUnit", Bool: "AND", Attrs: []Attr{{"name", "OU=Staff,DC=corp,DC=example"}, {"directMember", "0"}}}}
	if err := f.Update(uid, "", nil, nil, nil, &filters); err != nil {
		t.Fatal(err)
	}
	if fl := f.Items()[0].Filters; len(fl) != 1 || fl[0].Kind != "FilterOrgUnit" {
		t.Errorf("%+v", fl)
	}
	none := []Filter{}
	if err := f.Update(uid, "", nil, nil, nil, &none); err != nil || len(f.Items()[0].Filters) != 0 || strings.Contains(string(f.Bytes()[:200]), "Filters") && strings.Contains(string(f.Bytes()), "<Filters/>") {
		t.Errorf("clearing filters: %v", err)
	}
	// the second item is untouched
	if g := f.Items()[1]; g.Name != "S:" || g.Action != "C" {
		t.Errorf("%+v", g)
	}
}

func TestRefusals(t *testing.T) {
	f, _ := Parse([]byte(drives))
	uid := "{AAAAAAAA-0000-4000-8000-000000000001}"
	secret := "{AAAAAAAA-0000-4000-8000-000000000003}"
	for name, err := range map[string]error{
		"password attr":    f.Update(uid, "", []Attr{{"cpassword", "x"}}, nil, nil, nil),
		"Password attr":    f.Update(uid, "", []Attr{{"newPassword", "x"}}, nil, nil, nil),
		"bad attr name":    f.Update(uid, "", []Attr{{"a b", "x"}}, nil, nil, nil),
		"newline in value": f.Update(uid, "", []Attr{{"label", "a\nb"}}, nil, nil, nil),
		"long value":       f.Update(uid, "", []Attr{{"label", strings.Repeat("x", 2049)}}, nil, nil, nil),
		"twice":            f.Update(uid, "", []Attr{{"a", "1"}, {"a", "2"}}, nil, nil, nil),
		"unknown item":     f.Update("{BBBBBBBB-0000-4000-8000-000000000001}", "x", nil, nil, nil, nil),
		"bad name":         f.Update(uid, "a\nb", nil, nil, nil, nil),
		"item with secret": f.Update(secret, "x", nil, nil, nil, nil),
		"dup of secret":    f.Duplicate(secret, "{CCCCCCCC-0000-4000-8000-000000000001}", ""),
		"dup bad uid":      f.Duplicate(uid, "nope", ""),
		"dup unknown":      f.Duplicate("{BBBBBBBB-0000-4000-8000-000000000001}", "{CCCCCCCC-0000-4000-8000-000000000001}", ""),
		"remove unknown":   f.Remove("{BBBBBBBB-0000-4000-8000-000000000001}"),
		"move unknown":     f.Move("{BBBBBBBB-0000-4000-8000-000000000001}", 1),
		"move too far":     f.Move(uid, -1),
		"move by two":      f.Move(uid, 2),
	} {
		if err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	bad := map[string][]Filter{
		"kind":       {{Kind: "Script"}},
		"bool":       {{Kind: "FilterGroup", Bool: "XOR"}},
		"bool attr":  {{Kind: "FilterGroup", Attrs: []Attr{{"bool", "OR"}}}},
		"secret":     {{Kind: "FilterGroup", Attrs: []Attr{{"password", "x"}}}},
		"deep":       {{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterGroup"}}}}}}}}}}}},
		"many":       make([]Filter, 31),
		"empty kind": {{Kind: ""}},
	}
	for name, fl := range bad {
		fl := fl
		if err := f.Update(uid, "", nil, nil, nil, &fl); err == nil {
			t.Errorf("filters %s accepted", name)
		}
	}
	if before := string(f.Bytes()); before != drives {
		t.Error("a refused change altered the file")
	}
}

func TestDuplicateRemoveMove(t *testing.T) {
	Stamp = func() string { return "2026-12-03 10:00:00" }
	defer func() { Stamp = func() string { return "" } }()
	f, _ := Parse([]byte(drives))
	uid := "{AAAAAAAA-0000-4000-8000-000000000001}"
	if err := f.Duplicate(uid, "{cccccccc-0000-4000-8000-000000000009}", "Y:"); err != nil {
		t.Fatal(err)
	}
	items := f.Items()
	if len(items) != 4 || items[1].UID != "{CCCCCCCC-0000-4000-8000-000000000009}" || items[1].Name != "Y:" || items[1].Disabled || len(items[1].Filters) != 2 {
		t.Fatalf("%+v", items[1])
	}
	if !strings.Contains(string(f.Bytes()), `clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="Y:"`) {
		t.Error("the copy lost its class identifier")
	}
	if err := f.Move("{CCCCCCCC-0000-4000-8000-000000000009}", 1); err != nil {
		t.Fatal(err)
	}
	if got := f.Items()[2].Name; got != "Y:" {
		t.Errorf("moved: %s", got)
	}
	if err := f.Remove("{CCCCCCCC-0000-4000-8000-000000000009}"); err != nil || len(f.Items()) != 3 {
		t.Fatalf("remove: %v", err)
	}
	if err := f.Remove(strings.ToLower(uid)); err != nil || len(f.Items()) != 2 {
		t.Errorf("a uid compares without case: %v", err)
	}
	// the cap on items
	big := `<Drives>`
	for i := 0; i < MaxItems; i++ {
		big += `<Drive uid="{AAAAAAAA-0000-4000-8000-` + strings.Repeat("0", 12-len(itoa(i))) + itoa(i) + `}"><Properties/></Drive>`
	}
	bf, err := Parse([]byte(big + `</Drives>`))
	if err != nil {
		t.Fatal(err)
	}
	if err := bf.Duplicate("{AAAAAAAA-0000-4000-8000-000000000000}", "{DDDDDDDD-0000-4000-8000-000000000001}", ""); err == nil {
		t.Error("an item past the cap")
	}
}

func itoa(i int) string {
	s := ""
	for {
		s = string(rune('0'+i%10)) + s
		i /= 10
		if i == 0 {
			return s
		}
	}
}
