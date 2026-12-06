package fwcatalog

import (
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/linuxfw"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
)

var windowsKeywords = []string{"RPC", "RPCEPMap"}

// Every rule of every entry passes the checks the two firewall modules apply
// to the rules they are given.
func TestEveryEntryIsValidOnItsPlatforms(t *testing.T) {
	for _, e := range List() {
		for _, platform := range e.Platforms {
			rules, err := Expand(e.ID, platform, nil)
			if err != nil || len(rules) == 0 {
				t.Fatalf("%s on %s: %d rules, %v", e.ID, platform, len(rules), err)
			}
			for _, r := range rules {
				switch platform {
				case Linux:
					checkLinux(t, e.ID, r)
				case Windows:
					checkWindows(t, e.ID, r)
				}
			}
		}
	}
}

func checkLinux(t *testing.T, id string, r Rule) {
	t.Helper()
	if r.Protocol == ICMP || r.Protocol == ICMPv6 {
		// A library ICMP rule names the one type it knows, and the Linux rule must hold it on every backend that has
		// ICMP rules. ufw has none (its rules are tcp, udp or any), and refuses.
		if r.Port != "" || r.ICMPType != EchoRequest {
			t.Errorf("%s: bad ICMP rule %+v", id, r)
		}
		for _, backend := range []string{"nftables", "iptables", "firewalld"} {
			lr := linuxfw.Rule{Action: "allow", Direction: "in", Protocol: r.Protocol, ICMPType: r.ICMPType}
			f := apperr.Fields{}
			lr.Check(f, "", backend)
			if err := f.Err(); err != nil {
				t.Errorf("%s (%s) %+v: %v", id, backend, r, err)
			}
		}
		bad := linuxfw.Rule{Action: "allow", Direction: "in", Protocol: r.Protocol, ICMPType: "no-such-type"}
		f := apperr.Fields{}
		bad.Check(f, "", "nftables")
		if f.Err() == nil {
			t.Errorf("%s: an unknown ICMP type passed", id)
		}
		return
	}
	for _, backend := range []string{"nftables", "iptables", "ufw", "firewalld"} {
		lr := linuxfw.Rule{Action: "allow", Direction: "in", Protocol: r.Protocol, Port: r.Port}
		f := apperr.Fields{}
		lr.Check(f, "", backend)
		if err := f.Err(); err != nil {
			t.Errorf("%s (%s) %+v: %v", id, backend, r, err)
		}
		if lr.Port != r.Port {
			t.Errorf("%s: port %q is not canonical (%q)", id, r.Port, lr.Port)
		}
	}
}

func checkWindows(t *testing.T, id string, r Rule) {
	t.Helper()
	tr := firewall.TemplateRule{Ensure: firewall.EnsurePresent, DisplayName: "Library " + id, Direction: "Inbound", Action: "Allow"}
	switch r.Protocol {
	case TCP, UDP:
		tr.Protocol = strings.ToUpper(r.Protocol)
		if slices.Contains(windowsKeywords, r.Port) && r.Protocol != TCP {
			t.Errorf("%s: keyword %s needs tcp", id, r.Port)
		}
		// Keywords go through the module's own port check too (PortsPattern accepts RPC and RPCEPMap).
		tr.LocalPort = r.Port
	case ICMP:
		tr.Protocol = "ICMPv4"
	case ICMPv6:
		tr.Protocol = "ICMPv6"
	}
	c := firewall.Content{Rules: []firewall.TemplateRule{tr}}
	if err := c.Normalize(); err != nil {
		t.Errorf("%s %+v: %v", id, r, err)
	}
}

func TestEntriesAreWellFormed(t *testing.T) {
	seen := map[string]bool{}
	for _, e := range List() {
		if seen[e.ID] {
			t.Errorf("duplicate id %s", e.ID)
		}
		seen[e.ID] = true
		if e.Label == "" || e.Description == "" || len(e.Platforms) == 0 {
			t.Errorf("%s: missing label, description or platforms", e.ID)
		}
		if !slices.Contains([]string{ScopeAny, ScopeLocal, ScopeManagement}, e.Scope) {
			t.Errorf("%s: scope %q", e.ID, e.Scope)
		}
		if (len(e.Rules) == 0) == (len(e.Includes) == 0) {
			t.Errorf("%s: needs rules or includes, not both or neither", e.ID)
		}
		for _, inc := range e.Includes {
			c, ok := Get(inc)
			if !ok || len(c.Includes) > 0 {
				t.Errorf("%s: include %q is unknown or itself a composite", e.ID, inc)
			}
			for _, p := range e.Platforms {
				if ok && !slices.Contains(c.Platforms, p) {
					t.Errorf("%s: include %q lacks %s", e.ID, inc, p)
				}
			}
		}
		if e.Resolve != "" && e.Resolve != ResolveSSH && e.Resolve != ResolveRDP {
			t.Errorf("%s: resolve %q", e.ID, e.Resolve)
		}
	}
	if _, ok := Get("nope"); ok {
		t.Error("found an entry that does not exist")
	}
}

func TestResolveEntriesUseTheHostsPorts(t *testing.T) {
	got, err := Expand("ssh", Linux, []string{"2222", "22"})
	if err != nil || !slices.Equal(got, []Rule{{Protocol: TCP, Port: "2222"}, {Protocol: TCP, Port: "22"}}) {
		t.Fatalf("ssh: %v %v", got, err)
	}
	got, _ = Expand("ssh", Linux, nil)
	if !slices.Equal(got, []Rule{{Protocol: TCP, Port: "22"}}) {
		t.Errorf("ssh default: %v", got)
	}
	got, _ = Expand("rdp", Windows, []string{"3390"})
	if !slices.Equal(got, []Rule{{Protocol: TCP, Port: "3390"}, {Protocol: UDP, Port: "3390"}}) {
		t.Errorf("rdp: %v", got)
	}
	// An entry that does not resolve ignores ports it is given.
	got, _ = Expand("https", Linux, []string{"1"})
	if !slices.Equal(got, []Rule{{Protocol: TCP, Port: "443"}}) {
		t.Errorf("https: %v", got)
	}
}

func TestCompositesExpand(t *testing.T) {
	got, err := Expand("dc", Windows, nil)
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []Rule{{Protocol: TCP, Port: "389"}, {Protocol: TCP, Port: "636"}, {Protocol: UDP, Port: "88"},
		{Protocol: TCP, Port: "3268-3269"}, {Protocol: TCP, Port: "RPCEPMap"}, {Protocol: UDP, Port: "53"}, {Protocol: TCP, Port: "445"}} {
		if !slices.Contains(got, want) {
			t.Errorf("dc lacks %+v", want)
		}
	}
	seen := map[Rule]bool{}
	for _, r := range got {
		if seen[r] {
			t.Errorf("dc repeats %+v", r)
		}
		seen[r] = true
	}
}

func TestExpandRefusals(t *testing.T) {
	if _, err := Expand("nope", Linux, nil); err == nil {
		t.Error("unknown entry accepted")
	}
	if _, err := Expand("dc", Linux, nil); err == nil {
		t.Error("a Windows entry expanded for Linux")
	}
}

func TestExpandKeepsPlatformRules(t *testing.T) {
	saved := entries
	defer func() { entries = saved }()
	entries = append(slices.Clone(entries), Entry{ID: "x", Platforms: both(), Scope: ScopeAny,
		Rules: []Rule{{Protocol: TCP, Port: "1", Platform: Linux}, {Protocol: TCP, Port: "2", Platform: Windows}}})
	got, _ := Expand("x", Windows, nil)
	if !slices.Equal(got, []Rule{{Protocol: TCP, Port: "2", Platform: Windows}}) {
		t.Errorf("got %v", got)
	}
}

func TestExpandReportsABrokenInclude(t *testing.T) {
	saved := entries
	defer func() { entries = saved }()
	entries = append(slices.Clone(entries), Entry{ID: "y", Platforms: both(), Scope: ScopeAny, Includes: []string{"missing"}})
	if _, err := Expand("y", Linux, nil); err == nil {
		t.Error("a broken include was accepted")
	}
}

func TestListIsACopyAndForPlatformFilters(t *testing.T) {
	l := List()
	l[0].Rules[0].Port = "9"
	l[0].Platforms[0] = "x"
	if e, _ := Get("ssh"); e.Rules[0].Port != "22" || e.Platforms[0] != Linux {
		t.Error("changing the list changed the library")
	}
	for _, e := range ForPlatform(Linux) {
		if !slices.Contains(e.Platforms, Linux) || e.ID == "dc" {
			t.Errorf("%s is not for Linux", e.ID)
		}
	}
	if len(ForPlatform(Windows)) <= len(ForPlatform(Linux)) {
		t.Error("Windows has the directory entries too")
	}
}
