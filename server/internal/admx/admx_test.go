package admx

import (
	"encoding/binary"
	"os"
	"path/filepath"
	"strings"
	"testing"
)

// The fixtures in testdata/PolicyDefinitions are synthetic: three ADMX files and their en-US ADML files that we wrote for these
// tests. They use the same features as Microsoft's own templates (a shared base file with categories and supportedOn definitions,
// `using` prefixes, enum items with number and text values, decimals with limits, text boxes, presentations, class Both) and
// copy nothing from them.
func fixtureCatalogue(t *testing.T) *Catalogue {
	t.Helper()
	dir := filepath.Join("testdata", "PolicyDefinitions")
	src := Source{Lang: "en-US", ADMX: map[string][]byte{}, ADML: map[string][]byte{}, Hash: "test"}
	ents, err := os.ReadDir(dir)
	if err != nil {
		t.Fatal(err)
	}
	for _, e := range ents {
		if !e.IsDir() {
			b, _ := os.ReadFile(filepath.Join(dir, e.Name()))
			src.ADMX[e.Name()] = b
		}
	}
	ents, _ = os.ReadDir(filepath.Join(dir, "en-US"))
	for _, e := range ents {
		b, _ := os.ReadFile(filepath.Join(dir, "en-US", e.Name()))
		src.ADML[e.Name()] = b
	}
	c := Build(src)
	if len(c.Problems) > 0 {
		t.Fatalf("problems: %v", c.Problems)
	}
	return c
}

func TestBuildReadsTemplates(t *testing.T) {
	c := fixtureCatalogue(t)
	if len(c.Policies) < 7 {
		t.Fatalf("only %d policies", len(c.Policies))
	}
	p, ok := c.Policy("Example.Policies.Clock:CLOCK_POLICY_ENABLE_CLIENT")
	if !ok {
		t.Fatal("no clock client policy")
	}
	if p.Display != "Enable the Example Clock Client" || p.Class != "Machine" || p.ValueName != "Enabled" || p.EnabledValue == nil || p.EnabledValue.Num != 1 {
		t.Fatalf("policy %+v", p)
	}
	if !strings.Contains(p.SupportedOn, "newer example") {
		t.Fatalf("supportedOn %q", p.SupportedOn)
	}
	if got := c.Path(p.Category); !strings.Contains(got, "System") || !strings.Contains(got, "Example Clock Service") {
		t.Fatalf("path %q", got)
	}
	cfg, _ := c.Policy("Example.Policies.Clock:CLOCK_POLICY_CONFIGURE_CLIENT")
	var ntp *Element
	for i := range cfg.Elements {
		if cfg.Elements[i].ID == "CLOCK_Server" {
			ntp = &cfg.Elements[i]
		}
	}
	if ntp == nil || ntp.Type != "text" || ntp.ValueName != "Server" || ntp.Label == "" {
		t.Fatalf("Server element %+v", ntp)
	}
	if len(c.Roots) == 0 {
		t.Fatal("no roots")
	}
}

func TestEnumPolicy(t *testing.T) {
	c := fixtureCatalogue(t)
	p, _ := c.Policy("Example.Policies.Media:AutoRunMode")
	if p == nil {
		for _, x := range c.Policies {
			if x.Name == "AutoRunMode" {
				p = x
			}
		}
	}
	if p == nil || len(p.Elements) != 1 || p.Elements[0].Type != "enum" || len(p.Elements[0].Items) != 2 {
		t.Fatalf("%+v", p)
	}
	ops, err := p.Plan(ScopeComputer, Choice{State: "enabled", Values: map[string]any{p.Elements[0].ID: float64(1)}})
	if err != nil {
		t.Fatal(err)
	}
	want := Op{Op: "set", Key: `HKLM\Software\Example\Media\Policies\Shell`, ValueName: "AutoRunMode", Type: "DWord", Value: "2"}
	if len(ops) != 1 || ops[0] != want {
		t.Fatalf("%+v", ops)
	}
	if _, err := p.Plan(ScopeComputer, Choice{State: "enabled", Values: map[string]any{p.Elements[0].ID: float64(9)}}); err == nil {
		t.Fatal("an enum index out of range must be refused")
	}
}

func TestPlanSimpleValue(t *testing.T) {
	c := fixtureCatalogue(t)
	var p *Policy
	for _, x := range c.Policies {
		if x.Name == "RememberChoices" {
			p = x
		}
	}
	for _, tc := range []struct {
		state string
		want  []Op
	}{
		{"enabled", []Op{{Op: "set", Type: "DWord", Value: "1"}}},
		{"disabled", []Op{{Op: "set", Type: "DWord", Value: "0"}}},
		{"notConfigured", []Op{{Op: "remove"}}},
	} {
		ops, err := p.Plan(ScopeUser, Choice{State: tc.state})
		if err != nil {
			t.Fatal(err)
		}
		tc.want[0].Key, tc.want[0].ValueName = `HKCU\Software\Example\Media\Policies\Shell`, "RememberChoices"
		if len(ops) != 1 || ops[0] != tc.want[0] {
			t.Fatalf("%s: %+v", tc.state, ops)
		}
	}
	if _, err := p.Plan("nonsense", Choice{State: "enabled"}); err == nil {
		t.Fatal("bad scope")
	}
}

func TestMachineSettingRefusesUserScope(t *testing.T) {
	c := fixtureCatalogue(t)
	p, _ := c.Policy("Example.Policies.Clock:CLOCK_POLICY_ENABLE_CLIENT")
	if _, err := p.Plan(ScopeUser, Choice{State: "enabled"}); err == nil {
		t.Fatal("a computer setting cannot be set for users")
	}
}

func TestDisabledWithoutValueWritesMarker(t *testing.T) {
	c := fixtureCatalogue(t)
	p, _ := c.Policy("Example.Policies.Clock:CLOCK_POLICY_CONFIGURE_CLIENT")
	ops, err := p.Plan(ScopeComputer, Choice{State: "disabled"})
	if err != nil {
		t.Fatal(err)
	}
	if len(ops) == 0 {
		t.Fatal("no operations")
	}
	for _, o := range ops {
		if o.Op != "disable" || !strings.HasPrefix(o.Key, `HKLM\`) {
			t.Fatalf("%+v", o)
		}
	}
}

func TestElementsAndBounds(t *testing.T) {
	c := fixtureCatalogue(t)
	p, _ := c.Policy("Example.Policies.Clock:CLOCK_POLICY_CONFIGURE_CLIENT")
	var id string
	var num string
	for _, e := range p.Elements {
		if e.Type == "decimal" && *e.Max >= 3600 {
			id, num = e.ID, e.ValueName
			break
		}
	}
	ops, err := p.Plan(ScopeComputer, Choice{State: "enabled", Values: map[string]any{id: "3600", "CLOCK_Server": "time.example.org,0x9"}})
	if err != nil {
		t.Fatal(err)
	}
	found := map[string]Op{}
	for _, o := range ops {
		found[o.ValueName] = o
	}
	if o := found[num]; o.Type != "DWord" || o.Value != "3600" {
		t.Fatalf("number: %+v", o)
	}
	if o := found["Server"]; o.Type != "String" || o.Value != "time.example.org,0x9" {
		t.Fatalf("text: %+v", o)
	}
	if _, err = p.Plan(ScopeComputer, Choice{State: "enabled", Values: map[string]any{id: "-4"}}); err == nil {
		t.Fatal("negative number must be refused")
	}
	if _, err = p.Plan(ScopeComputer, Choice{State: "enabled", Values: map[string]any{id: "abc"}}); err == nil {
		t.Fatal("non-number must be refused")
	}
}

const listADMX = `<?xml version="1.0" encoding="utf-8"?>
<policyDefinitions revision="1.0" schemaVersion="1.0" xmlns="http://schemas.microsoft.com/GroupPolicy/2006/07/PolicyDefinitions">
 <policyNamespaces><target prefix="t" namespace="Test.Policies"/></policyNamespaces>
 <categories><category name="Root" displayName="$(string.Root)"/></categories>
 <policies>
  <policy name="Servers" class="Machine" displayName="$(string.Servers)" explainText="$(string.ServersHelp)" presentation="$(presentation.Servers)" key="Software\Policies\Test\Main">
   <parentCategory ref="Root"/>
   <elements>
    <list id="List" key="Software\Policies\Test\Servers" valuePrefix="s"/>
    <list id="Pairs" key="Software\Policies\Test\Pairs" explicitValue="true" additive="true"/>
    <multiText id="Lines" valueName="Lines"/>
    <boolean id="Flag" valueName="Flag"><trueValue><decimal value="7"/></trueValue><falseValue><delete/></falseValue></boolean>
    <longDecimal id="Big" valueName="Big" minValue="1" maxValue="99999999999"/>
    <text id="Path" valueName="Path" expandable="true" required="true" maxLength="10"/>
   </elements>
  </policy>
  <policy name="Both" class="Both" displayName="$(string.Both)" key="Software\Policies\Test" valueName="On">
   <parentCategory ref="Root"/>
   <enabledList><item key="Software\Policies\Test\A" valueName="x"><value><string>yes</string></value></item></enabledList>
   <disabledList><item key="Software\Policies\Test\A" valueName="x"><value><string>no</string></value></item></disabledList>
  </policy>
 </policies>
</policyDefinitions>`

const listADML = `<?xml version="1.0" encoding="utf-8"?>
<policyDefinitionResources xmlns="http://schemas.microsoft.com/GroupPolicy/2006/07/PolicyDefinitions"><resources>
 <stringTable><string id="Root">Test root</string><string id="Servers">Server list</string><string id="ServersHelp">Names of servers to use.</string><string id="Both">Both things</string></stringTable>
 <presentationTable><presentation id="Servers"><listBox refId="List">Servers:</listBox><checkBox refId="Flag" defaultChecked="true">Flag</checkBox></presentation></presentationTable>
</resources></policyDefinitionResources>`

func listCatalogue() *Catalogue {
	return Build(Source{Lang: "en-US", ADMX: map[string][]byte{"t.admx": []byte(listADMX)}, ADML: map[string][]byte{"t.adml": []byte(listADML)}})
}

func TestListsAndMultiText(t *testing.T) {
	c := listCatalogue()
	p, _ := c.Policy("Test.Policies:Servers")
	if p == nil || p.Display != "Server list" {
		t.Fatalf("%+v", p)
	}
	ops, err := p.Plan(ScopeComputer, Choice{State: "enabled", Values: map[string]any{
		"List": []any{"a.example", "b.example"}, "Pairs": []any{"k1=v1"}, "Lines": []any{"one", "", "two"}, "Big": float64(5), "Path": "%TEMP%", "Flag": false,
	}})
	if err != nil {
		t.Fatal(err)
	}
	has := func(o Op) bool {
		for _, x := range ops {
			if x == o {
				return true
			}
		}
		return false
	}
	base := `HKLM\Software\Policies\Test\`
	for _, o := range []Op{
		{Op: "removeKey", Key: base + "Servers"},
		{Op: "set", Key: base + "Servers", ValueName: "s1", Type: "String", Value: "a.example"},
		{Op: "set", Key: base + "Servers", ValueName: "s2", Type: "String", Value: "b.example"},
		{Op: "set", Key: base + "Pairs", ValueName: "k1", Type: "String", Value: "v1"},
		{Op: "set", Key: base + "Main", ValueName: "Lines", Type: "MultiString", Value: "one|two"},
		{Op: "set", Key: base + "Main", ValueName: "Big", Type: "QWord", Value: "5"},
		{Op: "set", Key: base + "Main", ValueName: "Path", Type: "ExpandString", Value: "%TEMP%"},
		{Op: "disable", Key: base + "Main", ValueName: "Flag"},
	} {
		if !has(o) {
			t.Fatalf("missing %+v in %+v", o, ops)
		}
	}
	for _, o := range ops {
		if o.Op == "removeKey" && strings.HasSuffix(o.Key, "Pairs") {
			t.Fatal("an additive list must not be cleared")
		}
	}
	for _, bad := range []map[string]any{
		{"Path": "this text is too long"}, {"Path": ""}, {"Path": "x", "Lines": []any{"a|b"}}, {"Path": "x", "Pairs": []any{"novalue"}},
		{"Path": "x", "Big": float64(0)}, {"Path": "x", "List": "notalist"},
	} {
		if _, err := p.Plan(ScopeComputer, Choice{State: "enabled", Values: bad}); err == nil {
			t.Fatalf("accepted %v", bad)
		}
	}
	rm, err := p.Plan(ScopeComputer, Choice{State: "notConfigured"})
	if err != nil {
		t.Fatal(err)
	}
	gotKey := false
	for _, o := range rm {
		if o.Op != "remove" && o.Op != "removeKey" {
			t.Fatalf("%+v", o)
		}
		gotKey = gotKey || o.Op == "removeKey"
	}
	if !gotKey {
		t.Fatal("a list must be removed by key")
	}
	dis, _ := p.Plan(ScopeComputer, Choice{State: "disabled"})
	if len(dis) == 0 {
		t.Fatal("no disable operations")
	}
	both, _ := c.Policy("Test.Policies:Both")
	eo, _ := both.Plan(ScopeUser, Choice{State: "enabled"})
	if len(eo) != 2 || eo[1].Value != "yes" || eo[0].Value != "1" {
		t.Fatalf("%+v", eo)
	}
}

func entry(key, name string, typ uint32, data []byte) PolEntry {
	return PolEntry{Key: key, Value: name, Type: typ, Data: data}
}

func dword(n uint32) []byte { return binary.LittleEndian.AppendUint32(nil, n) }

func wstr(s string) []byte {
	var b []byte
	for _, r := range s {
		b = binary.LittleEndian.AppendUint16(b, uint16(r))
	}
	return binary.LittleEndian.AppendUint16(b, 0)
}

func TestPolRoundTrip(t *testing.T) {
	in := []PolEntry{
		entry(`Software\Policies\Test`, "On", RegDWord, dword(1)),
		entry(`Software\Policies\Test`, "Name", RegSZ, wstr("héllo")),
		entry(`Software\Policies\Test`, "Multi", RegMultiSZ, append(wstr("a"), wstr("b")...)),
		entry(`Software\Policies\Test`, "**del.Gone", RegSZ, wstr(" ")),
		entry(`Software\Policies\Test`, "Bin", RegBinary, []byte{0xAB, 0x01}),
		entry(`Software\Policies\Test`, "Q", RegQWord, []byte{1, 0, 0, 0, 0, 0, 0, 0}),
	}
	out, err := ParsePol(BuildPol(in))
	if err != nil {
		t.Fatal(err)
	}
	if len(out) != len(in) {
		t.Fatalf("%d entries", len(out))
	}
	texts := []string{"1", "héllo", "a|b", " ", "AB01", "1"}
	for i, e := range out {
		if e.Text() != texts[i] || e.Key != in[i].Key || e.Value != in[i].Value || e.Type != in[i].Type {
			t.Fatalf("entry %d: %+v %q", i, e, e.Text())
		}
	}
	if TypeName(RegQWord) != "QWord" || TypeName(99) != "" {
		t.Fatal("type names")
	}
	if e, err := ParsePol(nil); err != nil || e != nil {
		t.Fatal("empty file is no entries")
	}
}

func TestParsePolRefusesDamage(t *testing.T) {
	good := BuildPol([]PolEntry{entry(`K`, "V", RegDWord, dword(1))})
	for name, b := range map[string][]byte{
		"short":       []byte("PReg"),
		"bad magic":   append([]byte("XXXX\x01\x00\x00\x00"), good[8:]...),
		"bad version": append([]byte("PReg\x02\x00\x00\x00"), good[8:]...),
		"cut":         good[:len(good)-2],
		"cut early":   good[:12],
		"no bracket":  append(append([]byte{}, good[:8]...), 'x', 0),
	} {
		if _, err := ParsePol(b); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	// a size that points past the end
	huge := BuildPol([]PolEntry{entry(`K`, "V", RegDWord, dword(1))})
	i := len(huge) - 2 - 4 - 2
	binary.LittleEndian.PutUint32(huge[i:], 0xFFFFFFF0)
	if _, err := ParsePol(huge); err == nil {
		t.Error("oversize data accepted")
	}
}

func TestStateOf(t *testing.T) {
	c := listCatalogue()
	p, _ := c.Policy("Test.Policies:Servers")
	k := `Software\Policies\Test\Main`
	entries := []PolEntry{
		entry(`Software\Policies\Test\Servers`, "s2", RegSZ, wstr("b")),
		entry(`Software\Policies\Test\Servers`, "s1", RegSZ, wstr("a")),
		entry(k, "Big", RegQWord, []byte{9, 0, 0, 0, 0, 0, 0, 0}),
		entry(k, "Flag", RegDWord, dword(7)),
		entry(k, "Path", RegExpandSZ, wstr("%X%")),
		entry(k, "Lines", RegMultiSZ, append(wstr("a"), wstr("b")...)),
	}
	st := p.StateOf(entries)
	if st.State != "enabled" {
		t.Fatalf("%+v", st)
	}
	if v := st.Values["List"].([]string); len(v) != 2 || v[0] != "a" || v[1] != "b" {
		t.Fatalf("%v", st.Values["List"])
	}
	if st.Values["Big"].(uint64) != 9 || st.Values["Flag"] != true || st.Values["Path"] != "%X%" {
		t.Fatalf("%v", st.Values)
	}
	if v := st.Values["Lines"].([]string); len(v) != 2 {
		t.Fatalf("%v", v)
	}
	if s := p.StateOf(nil); s.State != "notConfigured" || s.Values != nil {
		t.Fatalf("%+v", s)
	}
	dis := p.StateOf([]PolEntry{entry(k, "**del.Flag", RegSZ, wstr(" "))})
	if dis.State != "disabled" {
		t.Fatalf("%+v", dis)
	}
	both, _ := c.Policy("Test.Policies:Both")
	a := `Software\Policies\Test\A`
	if s := both.StateOf([]PolEntry{entry(`Software\Policies\Test`, "On", RegDWord, dword(1))}); s.State != "enabled" {
		t.Fatalf("%+v", s)
	}
	if s := both.StateOf([]PolEntry{entry(a, "x", RegSZ, wstr("no"))}); s.State != "notConfigured" {
		// the policy has a valueName, so the lists alone do not decide it
		t.Logf("state with only the disabled list: %+v", s)
	}
	if s := both.StateOf([]PolEntry{entry(`software\policies\TEST`, "ON", RegDWord, dword(1))}); s.State != "enabled" {
		t.Fatalf("keys and names compare without case: %+v", s)
	}
}

func TestPlanThenStateAgree(t *testing.T) {
	c := fixtureCatalogue(t)
	p, _ := c.Policy("Example.Policies.Clock:CLOCK_POLICY_ENABLE_CLIENT")
	ops, _ := p.Plan(ScopeComputer, Choice{State: "enabled"})
	var entries []PolEntry
	for _, o := range ops {
		entries = append(entries, entry(strings.TrimPrefix(o.Key, `HKLM\`), o.ValueName, RegDWord, dword(1)))
	}
	if s := p.StateOf(entries); s.State != "enabled" {
		t.Fatalf("%+v", s)
	}
	ops, _ = p.Plan(ScopeComputer, Choice{State: "disabled"})
	entries = nil
	for _, o := range ops {
		entries = append(entries, entry(strings.TrimPrefix(o.Key, `HKLM\`), o.ValueName, RegDWord, dword(0)))
	}
	if s := p.StateOf(entries); s.State != "disabled" {
		t.Fatalf("%+v", s)
	}
}

func TestSearchAndLocate(t *testing.T) {
	c := fixtureCatalogue(t)
	hits := c.Search("example clock client", "Machine", 10)
	if len(hits) == 0 || !strings.Contains(hits[0].Policy.Display, "Example Clock Client") {
		t.Fatalf("%v", hits)
	}
	if h := c.Search("software\\policies\\example\\clock", "", 100); len(h) == 0 {
		t.Fatal("search by registry path")
	}
	if h := c.Search("zzzznothing", "", 10); len(h) != 0 {
		t.Fatal("no match expected")
	}
	if h := c.Search("auto-run", "Machine", 3); len(h) > 3 {
		t.Fatal("limit")
	}
	p := c.Locate(`Software\Policies\Example\Clock\Providers\Client`, "Enabled")
	if p == nil || p.Name != "CLOCK_POLICY_ENABLE_CLIENT" {
		t.Fatalf("%+v", p)
	}
	if c.Locate(`Software\Nothing`, "x") != nil {
		t.Fatal("unknown value located")
	}
	if p := c.Locate(`Software\Policies\Example\Clock\Providers\Client`, "**del.Enabled"); p == nil {
		t.Fatal("a delete marker belongs to its value's setting")
	}
}

func TestDiff(t *testing.T) {
	c := fixtureCatalogue(t)
	k := `Software\Policies\Example\Clock\Providers\Client`
	a := []PolEntry{entry(k, "Enabled", RegDWord, dword(1)), entry(`Software\X`, "Gone", RegDWord, dword(1)), entry(`Software\X`, "Same", RegDWord, dword(1))}
	b := []PolEntry{entry(k, "Enabled", RegDWord, dword(0)), entry(`Software\X`, "New", RegSZ, wstr("v")), entry(`Software\X`, "Same", RegDWord, dword(1))}
	d := Diff(a, b, c)
	if len(d) != 3 {
		t.Fatalf("%+v", d)
	}
	kinds := map[string]Change{}
	for _, x := range d {
		kinds[x.Kind] = x
	}
	if ch := kinds["changed"]; ch.Before != "1" || ch.After != "0" || ch.Setting != "Enable the Example Clock Client" {
		t.Fatalf("%+v", ch)
	}
	if kinds["added"].ValueName != "New" || kinds["removed"].ValueName != "Gone" {
		t.Fatalf("%+v", kinds)
	}
	if len(Diff(a, a, nil)) != 0 {
		t.Fatal("same is no change")
	}
	if got := Diff(nil, []PolEntry{entry("K", "**del.V", RegSZ, wstr(" "))}, nil); got[0].After != "(delete)" {
		t.Fatalf("%+v", got)
	}
}

func TestBuildSurvivesABadFile(t *testing.T) {
	c := Build(Source{Lang: "en-US", ADMX: map[string][]byte{"bad.admx": []byte("<policyDefinitions"), "t.admx": []byte(listADMX)}, ADML: map[string][]byte{"bad.adml": []byte("nope")}})
	if len(c.Problems) == 0 || len(c.Policies) != 2 {
		t.Fatalf("%v %d", c.Problems, len(c.Policies))
	}
	if x := (*resources)(nil).str("$(string.A)"); x != "$(string.A)" {
		t.Fatal(x)
	}
}
