package firewall

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func action(t *testing.T, name string) winmod.Action {
	t.Helper()
	a, ok := catalog(t).Lookup(name)
	if !ok {
		t.Fatalf("%s is not in the catalog", name)
	}
	return a
}

func TestCatalog(t *testing.T) {
	c := catalog(t)
	want := []string{"windows_firewall.browse", "windows_firewall.choices", "windows_firewall.foreign_delete", "windows_firewall.foreign_enable", "windows_firewall.foreign_update", "windows_firewall.profile_set", "windows_firewall.program_files", "windows_firewall.programs", "windows_firewall.rule_create", "windows_firewall.rule_delete", "windows_firewall.rule_enable", "windows_firewall.rule_get", "windows_firewall.rule_update", "windows_firewall.rules", "windows_firewall.status"}
	var got []string
	for _, a := range c.Actions() {
		got = append(got, a.Name)
		changes := strings.HasPrefix(a.Name, "windows_firewall.rule_") && !strings.HasSuffix(a.Name, "_get") || a.Name == "windows_firewall.profile_set" || isForeign(a.Name)
		if a.Changes != changes || a.NeedsConfirm() != changes {
			t.Errorf("%s: changes=%v confirm=%v", a.Name, a.Changes, a.NeedsConfirm())
		}
		if changes && string(a.Permission) != "device.configure" || !changes && string(a.Permission) != "device.view" {
			t.Errorf("%s: permission %s", a.Name, a.Permission)
		}
		if a.NeedsStepUp() {
			t.Errorf("%s needs a step-up", a.Name)
		}
	}
	if strings.Join(got, ",") != strings.Join(want, ",") {
		t.Errorf("actions %v, want %v", got, want)
	}
}

func TestStatusAndRulesAreSnapshotReads(t *testing.T) {
	if a := action(t, "windows_firewall.status"); a.Freshness == 0 || a.Schedule == 0 || !a.IsPlainRead() {
		t.Error("windows_firewall.status is not a scheduled snapshot read")
	}
	if a := action(t, "windows_firewall.rules"); a.Freshness == 0 || a.Schedule != 0 || !a.IsPlainRead() {
		t.Error("windows_firewall.rules is not an unscheduled snapshot read")
	}
	// The drift check reads this exact parameter document.
	if _, err := winmod.ParamsKey(DriftRulesParams()); err != nil {
		t.Fatal(err)
	}
	if _, err := action(t, "windows_firewall.rules").Validate(DriftRulesParams()); err != nil {
		t.Fatalf("the drift read's parameters are refused: %v", err)
	}
}

func TestValidate(t *testing.T) {
	cases := []struct {
		name   string
		action string
		params string
		ok     bool
	}{
		{"create minimal", "windows_firewall.rule_create", `{"displayName":"Allow web","direction":"Inbound","action":"Allow"}`, true},
		{"create full", "windows_firewall.rule_create", `{"displayName":"Allow web","direction":"Inbound","action":"Allow","enabled":true,"description":"Web","profile":"Domain,Private","protocol":"TCP","localPort":"80,443,8000-8100","remotePort":"Any","program":"C:\\Program Files\\App\\app.exe","remoteAddress":"10.0.0.0/24,LocalSubnet"}`, true},
		{"create env program", "windows_firewall.rule_create", `{"displayName":"x","direction":"Outbound","action":"Block","program":"%SystemRoot%\\System32\\svchost.exe"}`, true},
		{"create no direction", "windows_firewall.rule_create", `{"displayName":"x","action":"Allow"}`, false},
		{"create bad direction", "windows_firewall.rule_create", `{"displayName":"x","direction":"Sideways","action":"Allow"}`, false},
		{"create wildcard name", "windows_firewall.rule_create", `{"displayName":"All*","direction":"Inbound","action":"Allow"}`, false},
		{"create bracket name", "windows_firewall.rule_create", `{"displayName":"a[b]","direction":"Inbound","action":"Allow"}`, false},
		{"create ports without protocol", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","localPort":"80"}`, false},
		{"create ports with icmp", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"ICMPv4","localPort":"80"}`, false},
		{"create bad port", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","protocol":"TCP","localPort":"80;rm"}`, false},
		{"create bad profile", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","profile":"Home"}`, false},
		{"create injected program", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","program":"C:\\a.exe\"; calc"}`, false},
		{"create injected address", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","remoteAddress":"1.2.3.4; calc"}`, false},
		{"create control char", "windows_firewall.rule_create", `{"displayName":"a\nb","direction":"Inbound","action":"Allow"}`, false},
		{"create unknown param", "windows_firewall.rule_create", `{"displayName":"x","direction":"Inbound","action":"Allow","group":"mine"}`, false},
		{"update one field", "windows_firewall.rule_update", `{"displayName":"x","enabled":false}`, true},
		{"update rename", "windows_firewall.rule_update", `{"displayName":"x","newDisplayName":"y"}`, true},
		{"update nothing", "windows_firewall.rule_update", `{"displayName":"x"}`, false},
		{"update ports keep protocol", "windows_firewall.rule_update", `{"displayName":"x","localPort":"8080"}`, true},
		{"update ports icmp", "windows_firewall.rule_update", `{"displayName":"x","protocol":"ICMPv4","localPort":"8080"}`, false},
		{"delete", "windows_firewall.rule_delete", `{"displayName":"x"}`, true},
		{"delete wildcard", "windows_firewall.rule_delete", `{"displayName":"*"}`, false},
		{"delete no name", "windows_firewall.rule_delete", `{}`, false},
		{"get", "windows_firewall.rule_get", `{"displayName":"Core Networking - DNS (UDP-Out)"}`, true},
		{"profile enable", "windows_firewall.profile_set", `{"profile":"Public","enabled":true}`, true},
		{"profile defaults", "windows_firewall.profile_set", `{"profile":"Domain","defaultInboundAction":"Block","defaultOutboundAction":"Allow","logBlocked":true}`, true},
		{"profile nothing", "windows_firewall.profile_set", `{"profile":"Domain"}`, false},
		{"profile unknown", "windows_firewall.profile_set", `{"profile":"Guest","enabled":true}`, false},
		{"profile bad action", "windows_firewall.profile_set", `{"profile":"Domain","defaultInboundAction":"NotConfigured"}`, false},
		{"rules no filters", "windows_firewall.rules", `{}`, true},
		{"rules filters", "windows_firewall.rules", `{"direction":"Inbound","action":"Allow","enabled":true,"profile":"Public","program":"svchost","search":"remote","limit":50}`, true},
		{"rules bad limit", "windows_firewall.rules", `{"limit":100000}`, false},
		{"rules bad profile", "windows_firewall.rules", `{"profile":"Domain,Private"}`, false},
		{"rules unknown filter", "windows_firewall.rules", `{"group":"x"}`, false},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			_, err := action(t, tc.action).Validate(json.RawMessage(tc.params))
			if (err == nil) != tc.ok {
				t.Errorf("Validate(%s) = %v, want ok=%v", tc.params, err, tc.ok)
			}
		})
	}
}

func TestConfirmationSubjects(t *testing.T) {
	for name, want := range map[string]string{
		"windows_firewall.rule_create": `{"displayName":"Allow web","direction":"Inbound","action":"Allow"}`,
		"windows_firewall.rule_update": `{"displayName":"Allow web","enabled":false}`,
		"windows_firewall.rule_delete": `{"displayName":"Allow web"}`,
		"windows_firewall.profile_set": `{"profile":"Allow web","enabled":true}`,
	} {
		_ = want
		a := action(t, name)
		if a.Subject == "" {
			t.Errorf("%s has no confirmation subject", name)
		}
	}
	chk, err := action(t, "windows_firewall.rule_delete").Validate(json.RawMessage(`{"displayName":"Allow web"}`))
	if err != nil || chk.Subject != "Allow web" {
		t.Fatalf("subject %q, %v", chk.Subject, err)
	}
	if got := action(t, "windows_firewall.rule_delete").ConfirmText(chk.Subject); got != "windows_firewall.rule_delete:Allow web" {
		t.Errorf("confirmation text %q", got)
	}
}

func line(v string) string { return winmod.ResultPrefix + v }

func TestParseResults(t *testing.T) {
	ok := func(name, data string) *winmod.Result {
		t.Helper()
		out := "noise\r\n" + line(`{"ok":true,"version":1,"data":`+data+`,"error":null}`) + "\r\n"
		r, err := action(t, name).ParseResult(out)
		if err != nil || !r.OK {
			t.Fatalf("%s: %v %+v", name, err, r)
		}
		return r
	}
	ok("windows_firewall.status", `{"profiles":[{"name":"Domain","enabled":true,"defaultInboundAction":"Block","defaultOutboundAction":"Allow","logAllowed":false,"logBlocked":true,"logFileName":"%systemroot%\\system32\\LogFiles\\Firewall\\pfirewall.log","logMaxSizeKb":4096}],"rules":{"total":300,"enabled":120,"inbound":200,"outbound":100}}`)
	rule := `{"name":"{1}","displayName":"Allow web","description":"","group":"EasyRMM","direction":"Inbound","action":"Allow","enabled":true,"profile":"Domain,Private","protocol":"TCP","localPort":"80,443","remotePort":"Any","program":"Any","remoteAddress":"LocalSubnet"}`
	r := ok("windows_firewall.rules", `{"total":2,"returned":2,"truncated":false,"rules":[`+rule+`,`+rule+`]}`)
	if r.Count != 2 {
		t.Errorf("count %d, want 2", r.Count)
	}
	ok("windows_firewall.rule_get", `{"rule":`+rule+`}`)
	for _, n := range []string{"windows_firewall.rule_create", "windows_firewall.rule_update", "windows_firewall.rule_delete", "windows_firewall.profile_set"} {
		ok(n, `{"summary":"done","name":"Allow web"}`)
	}

	// An unknown field, a wrong type, a wrong version and a missing prefix are refused.
	bad := []struct{ name, out string }{
		{"windows_firewall.status", line(`{"ok":true,"version":1,"data":{"profiles":[],"rules":{"total":1,"enabled":1,"inbound":1,"outbound":0},"extra":1},"error":null}`)},
		{"windows_firewall.rules", line(`{"ok":true,"version":1,"data":{"total":"2","returned":0,"truncated":false,"rules":[]},"error":null}`)},
		{"windows_firewall.rule_delete", line(`{"ok":true,"version":2,"data":{"summary":"x","name":"y"},"error":null}`)},
		{"windows_firewall.rule_delete", `{"ok":true,"version":1}`},
	}
	for _, b := range bad {
		if _, err := action(t, b.name).ParseResult(b.out); err == nil {
			t.Errorf("%s: accepted %s", b.name, b.out)
		}
	}
}

func TestParseFailure(t *testing.T) {
	for _, code := range []string{"not_found", "ambiguous", "already_exists", "nothing_to_change", "command_failed"} {
		r, err := action(t, "windows_firewall.rule_update").ParseResult(line(`{"ok":false,"version":1,"data":null,"error":{"code":"` + code + `","message":"No."}}`))
		if err != nil || r.OK || r.Error == nil || r.Error.Code != code {
			t.Errorf("%s: %v %+v", code, err, r)
		}
	}
}

func TestScriptsNeverBuildTextFromParameters(t *testing.T) {
	// The AST check (scripts/ci/check-winmod-ast.ps1) is the real gate; this
	// catches the common slips where it cannot run.
	for _, a := range Actions() {
		s := a.Script
		for _, banned := range []string{"Invoke-Expression", "iex ", "-Filter", "netsh", "Add-Type", "[scriptblock]::Create", "$env:", "$args"} {
			// The scripts that arm a change carry hostrun's library, whose scheduled task checks its runner file's SHA-256 and then
			// runs it: that one line is the only place a script block is made, and it is made of a file the task pinned.
			if banned == "[scriptblock]::Create" && isForeign(a.Name) && strings.Count(s, banned) == 1 && strings.Contains(s, "exit 9};. ([scriptblock]::Create") {
				continue
			}
			if strings.Contains(s, banned) {
				t.Errorf("%s uses %q", a.Name, banned)
			}
		}
		if !strings.Contains(s, "$p = [Console]::In.ReadToEnd() | ConvertFrom-Json") || !strings.Contains(s, "Set-StrictMode -Version Latest") {
			t.Errorf("%s does not read its parameters from standard input in strict mode", a.Name)
		}
		for i, l := range strings.Split(s, "\n") {
			if strings.ContainsAny(l, "\r") || strings.IndexFunc(l, func(r rune) bool { return r > 127 }) >= 0 {
				t.Errorf("%s line %d: carriage return or non-ASCII", a.Name, i+1)
			}
		}
	}
}

// --- templates and drift ---

func bl(b bool) *bool { return &b }

func TestPresetsAreValid(t *testing.T) {
	ps := Presets()
	if len(ps) < 2 {
		t.Fatalf("%d presets", len(ps))
	}
	for _, p := range ps {
		c := p.Content
		if err := c.Normalize(); err != nil {
			t.Errorf("%s: %v", p.Key, err)
		}
		if p.Key == "" || p.Name == "" {
			t.Errorf("preset %+v has no key or name", p)
		}
	}
}

func TestNormalize(t *testing.T) {
	good := Content{Profiles: map[string]ProfileSetting{"Public": {Enabled: bl(true), DefaultInboundAction: "Block"}},
		Rules: []TemplateRule{
			{DisplayName: " Allow RDP ", Direction: "Inbound", Action: "Allow", Protocol: "TCP", LocalPort: "3389"},
			{Ensure: "absent", DisplayName: "Legacy FTP"},
		}}
	if err := good.Normalize(); err != nil {
		t.Fatal(err)
	}
	if good.Rules[0].Ensure != EnsurePresent || good.Rules[0].DisplayName != "Allow RDP" {
		t.Errorf("not normalized: %+v", good.Rules[0])
	}
	bad := map[string]Content{
		"profile":        {Profiles: map[string]ProfileSetting{"Guest": {}}},
		"inbound":        {Profiles: map[string]ProfileSetting{"Domain": {DefaultInboundAction: "Maybe"}}},
		"ensure":         {Rules: []TemplateRule{{Ensure: "sometimes", DisplayName: "x"}}},
		"empty name":     {Rules: []TemplateRule{{DisplayName: " ", Direction: "Inbound", Action: "Allow"}}},
		"wildcard":       {Rules: []TemplateRule{{DisplayName: "x*", Direction: "Inbound", Action: "Allow"}}},
		"no direction":   {Rules: []TemplateRule{{DisplayName: "x", Action: "Allow"}}},
		"duplicate":      {Rules: []TemplateRule{{DisplayName: "x", Direction: "Inbound", Action: "Allow"}, {DisplayName: "X", Direction: "Inbound", Action: "Block"}}},
		"ports":          {Rules: []TemplateRule{{DisplayName: "x", Direction: "Inbound", Action: "Allow", LocalPort: "80"}}},
		"absent details": {Rules: []TemplateRule{{Ensure: "absent", DisplayName: "x", Action: "Allow"}}},
		"bad address":    {Rules: []TemplateRule{{DisplayName: "x", Direction: "Inbound", Action: "Allow", RemoteAddress: "a b; c"}}},
	}
	for n, c := range bad {
		if err := c.Normalize(); err == nil {
			t.Errorf("%s accepted", n)
		}
	}
	many := Content{}
	for i := 0; i <= MaxTemplateRules; i++ {
		many.Rules = append(many.Rules, TemplateRule{Ensure: "absent", DisplayName: "rule " + strings.Repeat("x", i%7) + string(rune('a'+i%26)) + strings.Repeat("y", i/26)})
	}
	if err := many.Normalize(); err == nil {
		t.Error("too many rules accepted")
	}
}

func TestTemplateInputPreset(t *testing.T) {
	in := TemplateInput{OrganizationID: [16]byte{1}, Name: "  Base  ", Preset: "default-deny"}
	if err := in.check(); err != nil {
		t.Fatal(err)
	}
	if in.Name != "Base" || len(in.Profiles) != 3 {
		t.Errorf("preset not copied: %+v", in)
	}
	in = TemplateInput{OrganizationID: [16]byte{1}, Name: "x", Preset: "nope"}
	if err := in.check(); err == nil {
		t.Error("unknown preset accepted")
	}
	in = TemplateInput{Name: "x"}
	if err := in.check(); err == nil {
		t.Error("missing organization accepted")
	}
}

func device() (Status, Rules) {
	st := Status{Profiles: []Profile{
		{Name: "Domain", Enabled: true, DefaultInboundAction: "Block", DefaultOutboundAction: "Allow"},
		{Name: "Private", Enabled: true, DefaultInboundAction: "Block", DefaultOutboundAction: "Allow"},
		{Name: "Public", Enabled: false, DefaultInboundAction: "Allow", DefaultOutboundAction: "Allow"},
	}}
	rl := Rules{Rules: []Rule{
		{DisplayName: "Allow RDP", Direction: "Inbound", Action: "Allow", Enabled: true, Profile: "Any", Protocol: "TCP", LocalPort: "3389", RemotePort: "Any", Program: "Any", RemoteAddress: "LocalSubnet"},
		{DisplayName: "Allow web", Direction: "Inbound", Action: "Allow", Enabled: true, Profile: "Domain,Private", Protocol: "TCP", LocalPort: "443,80", RemotePort: "Any", Program: "Any", RemoteAddress: "Any"},
		{DisplayName: "Legacy FTP", Direction: "Inbound", Action: "Allow", Enabled: true, Profile: "Any", Protocol: "TCP", LocalPort: "21", RemotePort: "Any", Program: "Any", RemoteAddress: "Any"},
	}}
	return st, rl
}

func kinds(f []Finding) string {
	var s []string
	for _, x := range f {
		s = append(s, x.Kind+":"+x.Subject)
	}
	return strings.Join(s, ",")
}

func TestCompare(t *testing.T) {
	st, rl := device()
	// Compliant: order of ports and Any-vs-all profiles do not matter.
	ok := Content{
		Profiles: map[string]ProfileSetting{"Domain": {Enabled: bl(true), DefaultInboundAction: "Block"}},
		Rules: []TemplateRule{
			{Ensure: EnsurePresent, DisplayName: "allow rdp", Direction: "Inbound", Action: "Allow", Protocol: "TCP", LocalPort: "3389", Profile: "Domain,Private,Public", RemoteAddress: "LocalSubnet"},
			{Ensure: EnsurePresent, DisplayName: "Allow web", LocalPort: "80,443", Profile: "Private,Domain"},
			{Ensure: EnsureAbsent, DisplayName: "Telnet"},
		}}
	if f := Compare(ok, st, rl); len(f) != 0 {
		t.Errorf("findings on a compliant device: %+v", f)
	}

	bad := Content{
		Profiles: map[string]ProfileSetting{
			"Public": {Enabled: bl(true), DefaultInboundAction: "Block"},
			"Guest":  {Enabled: bl(true)}, // not a profile the device reported: not compared
		},
		Rules: []TemplateRule{
			{Ensure: EnsurePresent, DisplayName: "Allow SSH", Direction: "Inbound", Action: "Allow"},
			{Ensure: EnsurePresent, DisplayName: "Allow RDP", LocalPort: "3390", RemoteAddress: "Any"},
			{Ensure: EnsureAbsent, DisplayName: "Legacy FTP"},
		}}
	f := Compare(bad, st, rl)
	if got, want := kinds(f), "profile:Public,missing:Allow SSH,mismatch:Allow RDP,forbidden:Legacy FTP"; got != want {
		t.Fatalf("findings %q, want %q", got, want)
	}
	if !strings.Contains(f[0].Detail, "enabled: expected true, found false") || !strings.Contains(f[0].Detail, "inbound default: expected Block, found Allow") {
		t.Errorf("profile detail %q", f[0].Detail)
	}
	if !strings.Contains(f[2].Detail, "localPort: expected 3390, found 3389") || !strings.Contains(f[2].Detail, "remoteAddress: expected Any, found LocalSubnet") {
		t.Errorf("mismatch detail %q", f[2].Detail)
	}

	// Two rules share a name: one that satisfies the template is enough.
	rl.Rules = append(rl.Rules, Rule{DisplayName: "Allow RDP", Direction: "Inbound", Action: "Block", Enabled: true, Profile: "Any", Protocol: "TCP", LocalPort: "3389", RemotePort: "Any", Program: "Any", RemoteAddress: "Any"})
	one := Content{Rules: []TemplateRule{{Ensure: EnsurePresent, DisplayName: "Allow RDP", Action: "Allow"}}}
	if f := Compare(one, st, rl); len(f) != 0 {
		t.Errorf("findings with a matching duplicate: %+v", f)
	}
}
