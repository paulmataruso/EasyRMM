package grouppolicy

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/gpp"
)

// The scheduled tasks file is the specification's example (MS-GPPREF 4.2.17): a Task whose Properties hold Triggers, and a TaskV2 whose
// Properties hold a Task Scheduler document.
const prefTasks = `<?xml version="1.0" encoding="utf-8"?>` + "\r\n" +
	`<ScheduledTasks clsid="{CC63F200-7309-4ba0-B154-A71CD118DBCC}"><Task clsid="{2DEECB1C-261F-4e13-9B21-16FB83BC03BD}" name="Cleanup" image="2" changed="2007-07-06 20:54:40" uid="{96C2DBEF-ECAE-4BD4-B1C7-0CD71116595C}">` +
	`<Properties action="U" name="Cleanup" appName="\\scratch\filecleanup.exe" args="-all" enabled="1"><Triggers><Trigger type="DAILY" startHour="10" startMinutes="0" interval="1"/></Triggers></Properties></Task>` +
	`</ScheduledTasks>` + "\r\n"

const tasksPath = "Machine/Preferences/ScheduledTasks/ScheduledTasks.xml"

func TestNestedPropertiesAreRead(t *testing.T) {
	f, err := gpp.Parse([]byte(prefTasks))
	if err != nil {
		t.Fatal(err)
	}
	it := f.Items()
	if len(it) != 1 || len(it[0].Nested) != 1 || it[0].Nested[0].Name != "Triggers" || it[0].Nested[0].Children[0].Attrs[0].Value != "DAILY" {
		t.Fatalf("%+v", it)
	}
	if string(f.Bytes()) != prefTasks {
		t.Errorf("the file did not round trip:\n%s", f.Bytes())
	}
}

func TestAddATaskV2AndChangeATrigger(t *testing.T) {
	task := []gpp.XML{{Name: "Task", Attrs: []gpp.Attr{{Name: "version", Value: "1.2"}}, Children: []gpp.XML{
		{Name: "Settings", Children: []gpp.XML{{Name: "Enabled", Text: "true"}, {Name: "ExecutionTimeLimit", Text: "PT1H"}}},
		{Name: "Triggers", Children: []gpp.XML{{Name: "BootTrigger", Children: []gpp.XML{{Name: "Enabled", Text: "true"}}}}},
		{Name: "Actions", Children: []gpp.XML{{Name: "Exec", Children: []gpp.XML{{Name: "Command", Text: `C:\Windows\System32\cleanmgr.exe`}}}}},
	}}}
	props := []gpp.Attr{{Name: "action", Value: "C"}, {Name: "name", Value: "Disk cleanup"}, {Name: "runAs", Value: "NT AUTHORITY\\System"}, {Name: "logonType", Value: "S4U"}}
	out, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: tasksPath, Create: "ScheduledTasks", Ops: []PrefOp{
		{Op: "add", Kind: "TaskV2", Name: "Disk cleanup", Set: props, Nested: &task, ItemAttrs: []gpp.Attr{{Name: "desc", Value: "Weekly"}, {Name: "image", Value: "2"}}},
	}}}}, map[string][]byte{})
	if err != nil {
		t.Fatal(err)
	}
	b := unpack(t, out).files[tasksPath]
	text := string(b)
	for _, want := range []string{
		`<ScheduledTasks clsid="{CC63F200-7309-4ba0-B154-A71CD118DBCC}">`,
		`<TaskV2 clsid="{D8896631-B747-47a7-84A6-C155337F3BC8}" name="Disk cleanup"`, `desc="Weekly"`,
		`<Properties action="C" name="Disk cleanup" runAs="NT AUTHORITY\System" logonType="S4U"><Task version="1.2"><Settings><Enabled>true</Enabled>`,
		`<Command>C:\Windows\System32\cleanmgr.exe</Command>`,
	} {
		if !strings.Contains(text, want) {
			t.Errorf("%q missing from %s", want, text)
		}
	}
	// The result reads back with its tree.
	f, err := gpp.Parse(b)
	if err != nil {
		t.Fatal(err)
	}
	if it := f.Items(); len(it) != 1 || it[0].Nested[0].Name != "Task" || len(it[0].Nested[0].Children) != 3 {
		t.Fatalf("%+v", f.Items())
	}

	// Changing only the trigger of the old Task keeps its other properties; sending attributes alone keeps the tree.
	uid := "{96C2DBEF-ECAE-4BD4-B1C7-0CD71116595C}"
	trig := []gpp.XML{{Name: "Triggers", Children: []gpp.XML{{Name: "Trigger", Attrs: []gpp.Attr{{Name: "type", Value: "WEEKLY"}, {Name: "interval", Value: "1"}}}}}}
	out, err = BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: tasksPath, Ops: []PrefOp{
		{Op: "update", UID: uid, Nested: &trig},
	}}}}, map[string][]byte{tasksPath: []byte(prefTasks)})
	if err != nil {
		t.Fatal(err)
	}
	g := string(unpack(t, out).files[tasksPath])
	if !strings.Contains(g, `type="WEEKLY"`) || strings.Contains(g, `type="DAILY"`) || !strings.Contains(g, `appName="\\scratch\filecleanup.exe"`) {
		t.Errorf("%s", g)
	}
	out, err = BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: tasksPath, Ops: []PrefOp{
		{Op: "update", UID: uid, ItemAttrs: []gpp.Attr{{Name: "desc", Value: "x"}}},
	}}}}, map[string][]byte{tasksPath: []byte(prefTasks)})
	if err != nil {
		t.Fatal(err)
	}
	if g := string(unpack(t, out).files[tasksPath]); !strings.Contains(g, `type="DAILY"`) || !strings.Contains(g, `desc="x"`) {
		t.Errorf("%s", g)
	}
}

func TestNestedRefusals(t *testing.T) {
	deep := gpp.XML{Name: "a"}
	for i := 0; i < 12; i++ {
		deep = gpp.XML{Name: "a", Children: []gpp.XML{deep}}
	}
	many := make([]gpp.XML, 401)
	for i := range many {
		many[i] = gpp.XML{Name: "x"}
	}
	for name, nested := range map[string][]gpp.XML{
		"a bad element name":   {{Name: "a b"}},
		"a script tag name":    {{Name: "<x>"}},
		"a password element":   {{Name: "UserPassword", Text: "x"}},
		"a password attribute": {{Name: "Principal", Attrs: []gpp.Attr{{Name: "cpassword", Value: "x"}}}},
		"too deep":             {deep},
		"too many":             many,
		"text and elements":    {{Name: "a", Text: "t", Children: []gpp.XML{{Name: "b"}}}},
		"a very long text":     {{Name: "a", Text: strings.Repeat("x", 5000)}},
	} {
		n := nested
		_, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: tasksPath, Create: "ScheduledTasks", Ops: []PrefOp{
			{Op: "add", Kind: "TaskV2", Name: "t", Nested: &n}}}}}, map[string][]byte{})
		if err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	_, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: tasksPath, Create: "ScheduledTasks", Ops: []PrefOp{
		{Op: "add", Kind: "TaskV2", Name: "t", ItemAttrs: []gpp.Attr{{Name: "uid", Value: "{x}"}}}}}}}, map[string][]byte{})
	if err == nil {
		t.Error("an item attribute the package owns was accepted")
	}
}

// The attribute-only types the specification's examples show.
func TestTheNewTypesTakeTheirExampleItems(t *testing.T) {
	cases := []struct{ key, side, kind string }{
		{"PowerOptions", "Machine", "PowerScheme"}, {"PowerOptions", "Machine", "GlobalPowerOptionsV2"},
		{"FolderOptions", "User", "OpenWith"}, {"FolderOptions", "User", "FileType"},
		{"NetworkOptions", "User", "VPN"}, {"NetworkOptions", "User", "DUN"},
		{"Regional", "User", "RegionalOptions"}, {"StartMenu", "User", "StartMenuVista"}, {"InternetSettings", "User", "Internet"},
		{"ScheduledTasks", "Machine", "ImmediateTaskV2"}, {"ScheduledTasks", "User", "Task"},
	}
	for _, c := range cases {
		k, ok := gpp.FindKind(c.key)
		if !ok {
			t.Fatalf("no type %s", c.key)
		}
		out, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: k.Path(c.side), Create: c.key, Ops: []PrefOp{
			{Op: "add", Kind: c.kind, Name: "x", Set: []gpp.Attr{{Name: "name", Value: "x"}}}}}}}, map[string][]byte{})
		if err != nil {
			t.Errorf("%s %s: %v", c.key, c.kind, err)
			continue
		}
		f, err := gpp.Parse(unpack(t, out).files[k.Path(c.side)])
		if err != nil {
			t.Errorf("%s: %v", c.key, err)
			continue
		}
		if got, ok := gpp.KindOf(f); !ok || got.Key != c.key || len(f.Items()) != 1 || f.Items()[0].Kind != c.kind {
			t.Errorf("%s %s: %+v", c.key, c.kind, f.Items())
		}
	}
	// Types the specification limits to users (as GPMC shows them) are refused in the computer part.
	for _, key := range []string{"Regional", "StartMenu", "InternetSettings", "FolderOptions"} {
		k, _ := gpp.FindKind(key)
		if _, err := BuildEdit(EditRequest{Area: AreaPreferences, Preferences: []PrefFileEdit{{File: k.Path("Machine"), Create: key, Ops: []PrefOp{
			{Op: "add", Kind: k.Items[0].Name, Name: "x"}}}}}, map[string][]byte{}); err == nil {
			t.Errorf("%s was made in the computer part", key)
		}
	}
}
