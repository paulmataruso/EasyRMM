package gpp

import (
	"strings"
	"testing"
)

func TestAddToAnEmptyFile(t *testing.T) {
	k, ok := FindKind("Files")
	if !ok {
		t.Fatal("no Files type")
	}
	f, err := Parse([]byte(`<?xml version="1.0" encoding="utf-8"?><` + k.Outer + ` clsid="` + k.CLSID + `"/>`))
	if err != nil {
		t.Fatal(err)
	}
	if got, ok := KindOf(f); !ok || got.Key != "Files" {
		t.Fatalf("%+v", got)
	}
	Stamp = func() string { return "2026-01-02 03:04:05" }
	filters := []Filter{{Kind: "FilterOs", Bool: "AND", Attrs: []Attr{{Name: "class", Value: "NT"}}}}
	if err := f.Add("File", "{AAAAAAAA-0000-4000-8000-000000000009}", "Copy a.txt", []Attr{{Name: "action", Value: "R"}, {Name: "fromPath", Value: `\\s\a.txt`}}, true, filters); err != nil {
		t.Fatal(err)
	}
	text := string(f.Bytes())
	for _, want := range []string{`<Files clsid="{215B2E53-57CE-475c-80FE-9EEC14635851}">`, `disabled="1"`, `changed="2026-01-02 03:04:05"`, `<Filters><FilterOs bool="AND" not="0" class="NT"/></Filters>`} {
		if !strings.Contains(text, want) {
			t.Errorf("%q missing from %s", want, text)
		}
	}
	items := f.Items()
	if len(items) != 1 || !items[0].Disabled || items[0].UID != "{AAAAAAAA-0000-4000-8000-000000000009}" || len(items[0].Filters) != 1 {
		t.Fatalf("%+v", items)
	}
	bad := map[string]error{
		"kind of another type": f.Add("Drive", "{AAAAAAAA-0000-4000-8000-000000000001}", "x", nil, false, nil),
		"uid":                  f.Add("File", "nope", "x", nil, false, nil),
		"empty name":           f.Add("File", "{AAAAAAAA-0000-4000-8000-000000000001}", "", nil, false, nil),
		"password":             f.Add("File", "{AAAAAAAA-0000-4000-8000-000000000001}", "x", []Attr{{Name: "password", Value: "p"}}, false, nil),
		"filter too deep":      f.Add("File", "{AAAAAAAA-0000-4000-8000-000000000001}", "x", nil, false, []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterCollection", Children: []Filter{{Kind: "FilterOs"}}}}}}}}}}}}),
	}
	for name, err := range bad {
		if err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	if _, ok := FindKind("Nothing"); ok {
		t.Error("a type that is not in the table")
	}
	other := &File{Root: &Node{Name: "Other", Attrs: []Attr{{Name: "clsid", Value: "{1}"}}}}
	if _, ok := KindOf(other); ok {
		t.Error("an unknown file was taken for a type")
	}
	if err := other.Add("File", "{AAAAAAAA-0000-4000-8000-000000000001}", "x", nil, false, nil); err == nil {
		t.Error("an item was added to a file that is not a known type")
	}
	if k, _ := FindKind("Drives"); k.Path("User") != "User/Preferences/Drives/Drives.xml" {
		t.Error(k.Path("User"))
	}
}
