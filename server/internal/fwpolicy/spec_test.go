package fwpolicy

import (
	"encoding/json"
	"slices"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
)

func norm(t *testing.T, platform string, s Spec) Spec {
	t.Helper()
	out, err := Normalize(s, platform)
	if err != nil {
		t.Fatal(err)
	}
	return out
}

func portsOf(rs []Resolved, id string) []string {
	var out []string
	for _, r := range rs {
		if r.ID == id {
			for _, x := range r.Rules {
				out = append(out, x.Port)
			}
		}
	}
	return out
}

// The host's own ports are used, never the library's 22 or 3389.
func TestResolveUsesHostPortsNotFallback(t *testing.T) {
	s := norm(t, fwcatalog.Linux, Spec{Services: []Allow{{ID: "ssh"}}})
	rs, err := Resolve(s, fwcatalog.Linux, HostPorts{SSH: []string{"2222", "22022"}})
	if err != nil {
		t.Fatal(err)
	}
	got := portsOf(rs, "ssh")
	if slices.Contains(got, "22") || !slices.Contains(got, "2222") || !slices.Contains(got, "22022") {
		t.Fatalf("ssh rules use %v, want the host's ports only", got)
	}
	w := norm(t, fwcatalog.Windows, Spec{Services: []Allow{{ID: "rdp"}}, Management: []string{"10.0.0.0/24"}})
	rs, err = Resolve(w, fwcatalog.Windows, HostPorts{RDP: []string{"33890"}})
	if err != nil {
		t.Fatal(err)
	}
	if got := portsOf(rs, "rdp"); slices.Contains(got, "3389") || !slices.Contains(got, "33890") {
		t.Fatalf("rdp rules use %v, want 33890 only", got)
	}
}

// With no ports reported, ssh and rdp fail instead of falling back to 22 and 3389.
func TestResolveRefusesWithoutHostPorts(t *testing.T) {
	for platform, id := range map[string]string{fwcatalog.Linux: "ssh", fwcatalog.Windows: "rdp"} {
		s := norm(t, platform, Spec{Services: []Allow{{ID: id}}, Management: []string{"10.0.0.0/24"}})
		_, err := Resolve(s, platform, HostPorts{})
		if e, ok := apperr.As(err); !ok || e.Code != "ports_unknown" {
			t.Fatalf("%s without ports: %v", id, err)
		}
	}
	// Services with fixed ports need none.
	s := norm(t, fwcatalog.Linux, Spec{Services: []Allow{{ID: "https"}}})
	if _, err := Resolve(s, fwcatalog.Linux, HostPorts{}); err != nil {
		t.Fatal(err)
	}
}

func TestNeedsHostPorts(t *testing.T) {
	if needsHostPorts(Spec{Services: []Allow{{ID: "https"}}}) || !needsHostPorts(Spec{Services: []Allow{{ID: "ssh"}}}) {
		t.Fatal("only ssh and rdp read the host")
	}
}

func TestSpecShaChangesWithPortsAndSpec(t *testing.T) {
	s := norm(t, fwcatalog.Linux, Spec{OpID: uuid.New(), Services: []Allow{{ID: "ssh"}}})
	a, _ := Resolve(s, fwcatalog.Linux, HostPorts{SSH: []string{"22"}})
	b, _ := Resolve(s, fwcatalog.Linux, HostPorts{SSH: []string{"2222"}})
	if SpecSha(s, a) == SpecSha(s, b) {
		t.Fatal("a different port gives the same hash")
	}
	s2 := s
	s2.OpID = uuid.New()
	if SpecSha(s, a) != SpecSha(s2, a) {
		t.Fatal("the operation ID changes the hash")
	}
	s3 := norm(t, fwcatalog.Linux, Spec{Services: []Allow{{ID: "ssh"}}, ICMPEcho: EchoBlock})
	if SpecSha(s, a) == SpecSha(s3, a) {
		t.Fatal("a different spec gives the same hash")
	}
}

func TestNormalize(t *testing.T) {
	s := norm(t, fwcatalog.Windows, Spec{
		Profiles: []string{"public", "Domain"}, Management: []string{"10.2.0.0/24", "10.1.0.5", "10.1.0.5", "10.0.0.5-10.0.0.9"},
		Services:   []Allow{{ID: "winrm-https"}, {ID: "dns", From: FromCustom, Addresses: []string{"192.168.0.0/16"}}},
		ExtraPorts: []ExtraPort{{Protocol: "TCP", Port: "8000-8100"}},
	})
	if !slices.Equal(s.Profiles, []string{"Domain", "Public"}) || s.RevertMinutes != DefaultMinutes || s.ICMPEcho != EchoAny {
		t.Fatalf("%+v", s)
	}
	if len(s.Management) != 3 || s.Services[0].ID != "dns" || s.Services[1].From != FromManagement || s.ExtraPorts[0].Protocol != "tcp" {
		t.Fatalf("%+v", s)
	}
	if all := norm(t, fwcatalog.Windows, Spec{}); len(all.Profiles) != 3 {
		t.Fatalf("default profiles %v", all.Profiles)
	}
	if lin := norm(t, fwcatalog.Linux, Spec{Profiles: []string{"Public"}}); len(lin.Profiles) != 0 {
		t.Fatal("Linux has no profiles")
	}
}

func TestNormalizeRefuses(t *testing.T) {
	bad := map[string]Spec{
		"window low":         {RevertMinutes: 1},
		"window high":        {RevertMinutes: 31},
		"echo":               {ICMPEcho: "some"},
		"address":            {Management: []string{"not-an-ip"}},
		"backwards range":    {Management: []string{"10.0.0.9-10.0.0.5"}},
		"unknown service":    {Services: []Allow{{ID: "nope"}}},
		"windows only on lx": {Services: []Allow{{ID: "ldap"}}},
		"twice":              {Services: []Allow{{ID: "https"}, {ID: "https"}}},
		"management empty":   {Services: []Allow{{ID: "https", From: FromManagement}}},
		"custom empty":       {Services: []Allow{{ID: "https", From: FromCustom}}},
		"any with addresses": {Services: []Allow{{ID: "https", From: FromAny, Addresses: []string{"10.0.0.1"}}}},
		"scope":              {Services: []Allow{{ID: "https", From: "everyone"}}},
		"port proto":         {ExtraPorts: []ExtraPort{{Protocol: "icmp", Port: "80"}}},
		"port number":        {ExtraPorts: []ExtraPort{{Protocol: "tcp", Port: "70000"}}},
		"port range":         {ExtraPorts: []ExtraPort{{Protocol: "tcp", Port: "90-80"}}},
		"port word":          {ExtraPorts: []ExtraPort{{Protocol: "tcp", Port: "web"}}},
		"keep empty":         {Keep: []Keep{{}}},
	}
	for name, s := range bad {
		if _, err := Normalize(s, fwcatalog.Linux); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func raw(t *testing.T, v any) json.RawMessage {
	t.Helper()
	b, err := json.Marshal(v)
	if err != nil {
		t.Fatal(err)
	}
	return b
}

func code(err error) string {
	if e, ok := apperr.As(err); ok {
		return e.Code
	}
	if err != nil {
		return err.Error()
	}
	return ""
}

func TestCheckPreview(t *testing.T) {
	m := func(kv ...any) map[string]any {
		out := map[string]any{}
		for i := 0; i < len(kv); i += 2 {
			out[kv[i].(string)] = kv[i+1]
		}
		return out
	}
	list := func(v ...map[string]any) []map[string]any { return v }
	cases := []struct {
		name    string
		spec    Spec
		preview any
		want    string
	}{
		{"clean", Spec{}, m(), ""},
		{"host refusal", Spec{}, m("refusals", list(m("code", "no_way_in", "message", "x"))), "no_way_in"},
		{"uncovered session", Spec{}, m("sessions", list(m("protocol", "tcp", "port", "22", "from", "1.2.3.4", "covered", false))), "would_cut_session"},
		{"covered session", Spec{}, m("sessions", list(m("covered", true))), ""},
		{"unparsed not acknowledged", Spec{}, m("unparsed", list(m("id", "r7"))), "unacknowledged_rules"},
		{"unparsed acknowledged", Spec{Acknowledged: []string{"r7"}}, m("unparsed", list(m("id", "r7"))), ""},
		{"keep unknown", Spec{Keep: []Keep{{Ref: "zz"}}}, m(), "keep"},
		{"disable not offered", Spec{Keep: []Keep{{Ref: "a", Disable: true}}}, m("existingAllows", list(m("id", "a", "offered", false))), "keep"},
		{"disable offered", Spec{Keep: []Keep{{Ref: "a", Disable: true}}}, m("existingAllows", list(m("id", "a", "offered", true))), ""},
		{"keep not offered is fine", Spec{Keep: []Keep{{Ref: "a"}}}, m("existingAllows", list(m("id", "a", "offered", false))), ""},
		{"bridges off no ack", Spec{}, m("bridges", list(m("name", "virbr0"))), "unacknowledged_rules"},
		{"bridges off ack", Spec{Acknowledged: []string{AckVirtualNetworks}}, m("bridges", list(m("name", "virbr0"))), ""},
		{"bridges on", Spec{VirtualNetworks: true}, m("bridges", list(m("name", "virbr0"))), ""},
	}
	for _, c := range cases {
		if got := code(checkPreview(c.spec, raw(t, c.preview))); got != c.want && !(c.want == "keep" && got == "validation_failed") {
			t.Errorf("%s: got %q want %q", c.name, got, c.want)
		}
	}
	if code(checkPreview(Spec{}, json.RawMessage(`[1]`))) != "preview_required" {
		t.Error("an unreadable preview must ask for a new one")
	}
}

func TestNormalizeRefusesUnknownProfile(t *testing.T) {
	if _, err := Normalize(Spec{Profiles: []string{"Office"}}, fwcatalog.Windows); err == nil {
		t.Fatal("accepted")
	}
}

func TestNameMatches(t *testing.T) {
	if !nameMatches("  srv-01 ", "SRV-01") || nameMatches("srv-02", "srv-01") || nameMatches("", "srv-01") {
		t.Fatal("name check")
	}
}
