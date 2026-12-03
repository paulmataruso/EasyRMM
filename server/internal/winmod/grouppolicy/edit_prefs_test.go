package grouppolicy

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/gpp"
)

const prefDrives = `<?xml version="1.0" encoding="utf-8"?>` + "\r\n" +
	`<Drives clsid="{8FDDCC1A-0C3C-43cd-A6B4-71A6DF20DA8C}"><Drive clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="H:" status="H:" image="2" changed="2020-01-02 03:04:05" uid="{AAAAAAAA-0000-4000-8000-000000000001}">` +
	`<Properties action="U" path="\\srv\home" label="Home" letter="H"/>` +
	`<Filters><FilterGroup bool="AND" not="0" name="CORP\Staff" sid="S-1-5-21-1-2-3-1105" userContext="1"/></Filters></Drive></Drives>` + "\r\n"

const prefPath = "User/Preferences/Drives/Drives.xml"

func TestBuildPreferencesEdit(t *testing.T) {
	files := map[string][]byte{prefPath: []byte(prefDrives)}
	uid := "{AAAAAAAA-0000-4000-8000-000000000001}"
	off := true
	filters := []gpp.Filter{{Kind: "FilterOrgUnit", Bool: "AND", Attrs: []gpp.Attr{{Name: "name", Value: "OU=Staff,DC=corp,DC=example"}}}}
	out, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{
		{Op: "update", UID: uid, Set: []gpp.Attr{{Name: "label", Value: "Home drive"}}, Unset: []string{"path"}, Disabled: &off, Filters: &filters},
		{Op: "duplicate", UID: uid, Name: "Z:"},
	}}}}, files)
	if err != nil {
		t.Fatal(err)
	}
	u := unpack(t, out)
	if len(u.manifest.Files) != 1 || u.manifest.Files[0].Path != prefPath || u.manifest.Files[0].Base != sum(files[prefPath]) {
		t.Fatalf("manifest %+v", u.manifest)
	}
	f, err := gpp.Parse(u.files[prefPath])
	if err != nil {
		t.Fatal(err)
	}
	items := f.Items()
	if len(items) != 2 || !items[0].Disabled || items[0].Filters[0].Kind != "FilterOrgUnit" || items[1].Name != "Z:" || items[1].UID == uid || !strings.HasPrefix(items[1].UID, "{") {
		t.Fatalf("%+v", items)
	}
	if !strings.Contains(string(u.files[prefPath]), `clsid="{935D1B74-9CB8-4e3c-9914-7DD559B7A417}" name="Z:"`) {
		t.Error("the copy lost its class identifier")
	}
	foundFilter := false
	for _, d := range out.Diff {
		if d.Op == "+" && strings.Contains(d.Text, "FilterOrgUnit") {
			foundFilter = true
		}
	}
	if !foundFilter {
		t.Errorf("the new filter is not in the diff: %+v", out.Diff)
	}

	rm, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "remove", UID: uid}}}}}, files)
	if err != nil || len(mustItems(t, unpack(t, rm).files[prefPath])) != 0 {
		t.Fatalf("remove: %v", err)
	}

	for name, req := range map[string]EditRequest{
		"no files":         {Area: AreaPreferences},
		"path":             {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: "User/Preferences/../Drives.xml", Ops: []PrefOp{{Op: "remove", UID: uid}}}}},
		"other file":       {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: "Machine/Preferences/Files/Files.xml", Ops: []PrefOp{{Op: "remove", UID: uid}}}}},
		"twice":            {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "remove", UID: uid}}}, {File: prefPath, Ops: []PrefOp{{Op: "remove", UID: uid}}}}},
		"no ops":           {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath}}},
		"unknown op":       {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "wipe", UID: uid}}}}},
		"unknown item":     {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "remove", UID: "{BBBBBBBB-0000-4000-8000-000000000001}"}}}}},
		"a password":       {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "update", UID: uid, Set: []gpp.Attr{{Name: "cpassword", Value: "x"}}}}}}},
		"nothing changes":  {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "update", UID: uid}}}}},
		"move off the end": {Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "move", UID: uid, Delta: 1}}}}},
	} {
		if _, err := BuildEdit(req, files); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// A file that is not in the GPO is not made up: an item kind needs Microsoft's class identifiers, so the first one is made in GPMC.
	if _, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "remove", UID: uid}}}}}, map[string][]byte{}); err == nil || !strings.Contains(fieldText(err), "Group Policy Management Console") {
		t.Errorf("a file that is not in the GPO: %v", err)
	}
	if _, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: prefPath, Ops: []PrefOp{{Op: "remove", UID: uid}}}}}, map[string][]byte{prefPath: []byte("<not xml")}); err == nil {
		t.Error("a damaged file was overwritten")
	}

	m, err := BuildPrefModel(&BackupRead{}, map[string][]byte{prefPath: []byte(prefDrives), "Machine/Preferences/Files/Files.xml": []byte("<broken"), "Machine/Scripts/scripts.ini": {1}})
	if err != nil || len(m.Files) != 2 || m.Files[0].Group != "Files" || len(m.Files[0].Items) != 0 || m.Files[1].Side != "User" || len(m.Files[1].Items) != 1 {
		t.Fatalf("model: %v %+v", err, m)
	}
}

func mustItems(t *testing.T, b []byte) []gpp.Item {
	t.Helper()
	f, err := gpp.Parse(b)
	if err != nil {
		t.Fatal(err)
	}
	return f.Items()
}

func TestPreferencesAreAnEditArea(t *testing.T) {
	c := catalog(t)
	read, _ := c.Lookup("group_policy.backup_read")
	if !strings.Contains(read.Script, "/Preferences/") {
		t.Error("the read does not look in the Preferences folders")
	}
	for _, name := range []string{"backup_read", "backup_edit"} {
		a, _ := c.Lookup("group_policy." + name)
		ok := false
		for _, p := range a.Params {
			if p.Name == "area" {
				for _, v := range p.Values {
					ok = ok || v == AreaPreferences
				}
			}
		}
		if !ok {
			t.Errorf("%s does not take the preferences area", name)
		}
	}
}

func fieldText(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Fields["edit"]
	}
	return err.Error()
}
