package grouppolicy

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/admx"
)

func strp(s string) *string { return &s }

func polWith(t *testing.T, rules map[string]string, other ...admx.PolEntry) []byte {
	t.Helper()
	var e []admx.PolEntry
	for name, v := range rules {
		e = append(e, admx.PolEntry{Key: fwRulesKey, Value: name, Type: admx.RegSZ, Data: utf16z(v)})
	}
	return admx.BuildPol(append(e, other...))
}

func rulesOf(t *testing.T, b []byte) (map[string]string, []admx.PolEntry) {
	t.Helper()
	es, err := admx.ParsePol(b)
	if err != nil {
		t.Fatal(err)
	}
	out := map[string]string{}
	var rest []admx.PolEntry
	for _, e := range es {
		if isFwRulesKey(e.Key) {
			out[e.Value] = e.Text()
		} else {
			rest = append(rest, e)
		}
	}
	return out, rest
}

// The example strings follow the grammar of [MS-GPFAS] Appendix B.
const fwExisting = "v2.10|Action=Allow|Active=TRUE|Dir=In|Protocol=6|Profile=Domain|Profile=Private|LPort=80|LPort2_10=8000-8010|App=C:\\App\\a.exe|Svc=Spooler|RA4=10.0.0.0/24|Name=Web|Desc=old|"

func TestFirewallRulesReadFromRegistryPol(t *testing.T) {
	pol := polWith(t, map[string]string{"{R1}": fwExisting, "{R2}": "garbage"})
	m, err := BuildFirewallModel(&BackupRead{}, map[string][]byte{pathRegistryPol: pol})
	if err != nil || len(m.Rules) != 1 || m.Unreadable != 1 {
		t.Fatalf("%v %+v", err, m)
	}
	r := m.Rules[0]
	if r.Name != "{R1}" || r.DisplayName != "Web" || !r.Enabled || r.Direction != "Inbound" || r.Action != "Allow" || r.Protocol != "TCP" ||
		r.Profile != "Domain,Private" || r.LocalPort != "80,8000-8010" || r.RemoteAddress != "10.0.0.0/24" || r.LocalAddress != "Any" || r.Program != `C:\App\a.exe` {
		t.Fatalf("%+v", r)
	}
	if m, _ := BuildFirewallModel(&BackupRead{}, map[string][]byte{}); m.HasFile || len(m.Rules) != 0 {
		t.Fatalf("%+v", m)
	}
}

func TestFirewallChangeKeepsWhatItDoesNotKnow(t *testing.T) {
	other := admx.PolEntry{Key: `Software\Policies\Microsoft\WindowsFirewall\DomainProfile`, Value: "EnableFirewall", Type: admx.RegDWord, Data: []byte{1, 0, 0, 0}}
	set := newFileSet(map[string][]byte{pathRegistryPol: polWith(t, map[string]string{"{R1}": fwExisting}, other)})
	off := false
	err := editFirewall(set, []FwRuleEdit{{Name: "{r1}", Fields: FwFields{Enabled: &off, RemoteAddress: strp("LocalSubnet,192.168.1.5-192.168.1.9"), LocalPort: strp("443")}}})
	if err != nil {
		t.Fatal(err)
	}
	rules, rest := rulesOf(t, set.changed[pathRegistryPol])
	got := rules["{R1}"]
	for _, want := range []string{"Active=FALSE|", "Svc=Spooler|", "App=C:\\App\\a.exe|", "RA4=LocalSubnet|", "RA6=LocalSubnet|", "RA4=192.168.1.5-192.168.1.9|", "LPort=443|", "Name=Web|", "Desc=old|"} {
		if !strings.Contains(got, want) {
			t.Errorf("%q missing from %s", want, got)
		}
	}
	for _, gone := range []string{"Active=TRUE", "LPort=80|", "LPort2_10", "RA4=10.0.0.0/24"} {
		if strings.Contains(got, gone) {
			t.Errorf("%q still in %s", gone, got)
		}
	}
	if !strings.HasPrefix(got, "v2.10|") || len(rest) != 1 || rest[0].Value != "EnableFirewall" {
		t.Fatalf("%s %+v", got, rest)
	}
}

func TestFirewallAddAndRemove(t *testing.T) {
	set := newFileSet(map[string][]byte{})
	in, allow, tcp := "Inbound", "Allow", "TCP"
	err := editFirewall(set, []FwRuleEdit{{Fields: FwFields{DisplayName: strp("Print"), Direction: &in, Action: &allow, Protocol: &tcp, LocalPort: strp("RPC,445"), Profile: strp("Domain")}}})
	if err != nil {
		t.Fatal(err)
	}
	rules, _ := rulesOf(t, set.changed[pathRegistryPol])
	if len(rules) != 1 {
		t.Fatalf("%v", rules)
	}
	var id, s string
	for id, s = range rules {
		if !strings.HasPrefix(id, "{") || !strings.HasSuffix(id, "}") {
			t.Errorf("id %s", id)
		}
	}
	for _, want := range []string{"v2.10|", "Action=Allow|", "Active=TRUE|", "Dir=In|", "Protocol=6|", "Profile=Domain|", "LPort=RPC|", "LPort=445|", "Name=Print|"} {
		if !strings.Contains(s, want) {
			t.Errorf("%q missing from %s", want, s)
		}
	}
	set2 := newFileSet(map[string][]byte{pathRegistryPol: set.changed[pathRegistryPol]})
	if err := editFirewall(set2, []FwRuleEdit{{Name: id, Remove: true}}); err != nil {
		t.Fatal(err)
	}
	if r, _ := rulesOf(t, set2.changed[pathRegistryPol]); len(r) != 0 {
		t.Fatalf("%v", r)
	}
}

func TestFirewallEditRefuses(t *testing.T) {
	pol := polWith(t, map[string]string{"{R1}": fwExisting})
	in, allow, udp, icmp := "Inbound", "Allow", "UDP", "ICMPv4"
	for name, e := range map[string]FwRuleEdit{
		"no such rule":       {Name: "{nope}", Fields: FwFields{Action: strp("Block")}},
		"bad action":         {Name: "{R1}", Fields: FwFields{Action: strp("Maybe")}},
		"new needs fields":   {Fields: FwFields{DisplayName: strp("x")}},
		"pipe in the name":   {Name: "{R1}", Fields: FwFields{DisplayName: strp("a|b")}},
		"ports without tcp":  {Name: "{R1}", Fields: FwFields{Protocol: &icmp}},
		"unknown keyword":    {Name: "{R1}", Fields: FwFields{RemoteAddress: strp("Internet")}},
		"local keyword":      {Name: "{R1}", Fields: FwFields{LocalAddress: strp("DNS")}},
		"remove unnamed":     {Remove: true},
		"bad ports":          {Name: "{R1}", Fields: FwFields{LocalPort: strp("80;81")}},
		"remote kw as local": {Name: "{R1}", Fields: FwFields{LocalPort: strp("IPHTTPSOut")}},
	} {
		if err := editFirewall(newFileSet(map[string][]byte{pathRegistryPol: pol}), []FwRuleEdit{e}); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
	_ = in
	_ = allow
	_ = udp
	if err := editFirewall(newFileSet(map[string][]byte{}), nil); err == nil {
		t.Error("an empty change was accepted")
	}
	// the request builds a payload through BuildEdit like every other area
	files := map[string][]byte{pathRegistryPol: pol}
	out, err := BuildEdit(EditRequest{Area: AreaFirewall, Firewall: []FwRuleEdit{{Name: "{R1}", Fields: FwFields{Action: strp("Block")}}}}, files)
	if err != nil || len(out.Files) != 1 || out.Files[0] != pathRegistryPol {
		t.Fatalf("%v %+v", err, out)
	}
}
