package grouppolicy

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/gpp"
)

// The class identifiers and paths of the new items and files are the ones of [MS-GPPREF] (section 2.2.1.1.2 and 2.2.1 of the open
// specification); this checks a few against the specification's table so a typing slip cannot pass.
func TestPreferenceKindsMatchTheSpecification(t *testing.T) {
	want := map[string][3]string{
		"Drives":   {"{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}", "Drive", "{935D1B74-9CB8-4e3c-9914-7DD559B7A417}"},
		"Files":    {"{215B2E53-57CE-475c-80FE-9EEC14635851}", "File", "{50BE44C8-567A-4ed1-B1D0-9234FE1F38AF}"},
		"Folders":  {"{77CC39E7-3D16-4f8f-AF86-EC0BBEE2C861}", "Folder", "{07DA02F5-F9CD-4397-A550-4AE21B6B4BD3}"},
		"Groups":   {"{3125E937-EB16-4b4c-9934-544FC6D24D26}", "User", "{DF5F1855-51E5-4d24-8B1A-D9BDE98BA1D1}"},
		"Services": {"{2CFB484A-4E96-4b5d-A0B6-093D2F91E6AE}", "NTService", "{AB6F0B67-341F-4e51-92F9-005FBFBA1A43}"},
	}
	for key, w := range want {
		k, ok := gpp.FindKind(key)
		if !ok || k.CLSID != w[0] || k.Items[0].Name != w[1] || k.Items[0].CLSID != w[2] {
			t.Errorf("%s: %+v", key, k)
		}
	}
	if k, _ := gpp.FindKind("Groups"); k.Path("Machine") != "Machine/Preferences/Groups/Groups.xml" {
		t.Errorf("path %s", k.Path("Machine"))
	}
	seen := map[string]bool{}
	for _, k := range gpp.Kinds {
		for _, id := range append([]string{k.CLSID}, func() (o []string) {
			for _, i := range k.Items {
				o = append(o, i.CLSID)
			}
			return
		}()...) {
			if seen[strings.ToLower(id)] {
				t.Errorf("%s is used twice", id)
			}
			seen[strings.ToLower(id)] = true
		}
		if !PrefPathRe.MatchString(k.Path("User")) {
			t.Errorf("%s: path %s is not one the editor takes", k.Key, k.Path("User"))
		}
	}
}

func TestAddAnItemAndMakeTheFile(t *testing.T) {
	path := "User/Preferences/Drives/Drives.xml"
	props := []gpp.Attr{{Name: "action", Value: "C"}, {Name: "path", Value: `\\srv\share`}, {Name: "letter", Value: "S"}}
	out, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: path, Create: "Drives", Ops: []PrefOp{{Op: "add", Kind: "Drive", Name: "S:", Set: props}}}}}, map[string][]byte{})
	if err != nil {
		t.Fatal(err)
	}
	u := unpack(t, out)
	if len(u.manifest.Files) != 1 || u.manifest.Files[0].Base != "" {
		t.Fatalf("%+v", u.manifest)
	}
	text := string(u.files[path])
	for _, want := range []string{`<Drives clsid="{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}">`, `<Drive clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="S:"`, `<Properties action="C" path="\\srv\share" letter="S"/>`} {
		if !strings.Contains(text, want) {
			t.Errorf("%q missing from %s", want, text)
		}
	}
	f, err := gpp.Parse(u.files[path])
	if err != nil || len(f.Items()) != 1 {
		t.Fatalf("%v", err)
	}
	// An item added to a file that is there goes after the others and keeps them.
	files := map[string][]byte{path: u.files[path]}
	out, err = BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: path, Ops: []PrefOp{{Op: "add", Kind: "Drive", Name: "T:", Set: []gpp.Attr{{Name: "letter", Value: "T"}}}}}}}, files)
	if err != nil {
		t.Fatal(err)
	}
	f, _ = gpp.Parse(unpack(t, out).files[path])
	if it := f.Items(); len(it) != 2 || it[0].Name != "S:" || it[1].Name != "T:" || it[0].UID == it[1].UID {
		t.Fatalf("%+v", it)
	}
}

func TestAddRefusals(t *testing.T) {
	path := "User/Preferences/Drives/Drives.xml"
	add := func(file, create, kind, name string, set ...gpp.Attr) error {
		_, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: file, Create: create, Ops: []PrefOp{{Op: "add", Kind: kind, Name: name, Set: set}}}}}, map[string][]byte{})
		return err
	}
	for name, err := range map[string]error{
		"no type named":         add(path, "", "Drive", "S:"),
		"unknown type":          add(path, "Nothing", "Drive", "S:"),
		"path of another type":  add("User/Preferences/Files/Files.xml", "Drives", "Drive", "S:"),
		"drive maps are users":  add("Machine/Preferences/Drives/Drives.xml", "Drives", "Drive", "S:"),
		"kind of another type":  add(path, "Drives", "Printer", "S:"),
		"no name":               add(path, "Drives", "Drive", ""),
		"a password":            add(path, "Drives", "Drive", "S:", gpp.Attr{Name: "cpassword", Value: "x"}),
		"an attribute twice":    add(path, "Drives", "Drive", "S:", gpp.Attr{Name: "a", Value: "1"}, gpp.Attr{Name: "a", Value: "2"}),
		"a line break in value": add(path, "Drives", "Drive", "S:", gpp.Attr{Name: "label", Value: "a\nb"}),
	} {
		if err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}
