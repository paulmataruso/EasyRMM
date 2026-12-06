package fwcatalog_test

import (
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/linuxfw"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
)

// The checks that run each library rule through the two firewall modules live here, in a test package of their own: the modules
// import the library (the policy wizard), so the library's own tests cannot import them.

var windowsKeywords = []string{"RPC", "RPCEPMap"}

// Every rule of every entry passes the checks the two firewall modules apply
// to the rules they are given.
func TestEveryEntryIsValidOnItsPlatforms(t *testing.T) {
	for _, e := range fwcatalog.List() {
		for _, platform := range e.Platforms {
			rules, err := fwcatalog.Expand(e.ID, platform, nil)
			if err != nil || len(rules) == 0 {
				t.Fatalf("%s on %s: %d rules, %v", e.ID, platform, len(rules), err)
			}
			for _, r := range rules {
				switch platform {
				case fwcatalog.Linux:
					checkLinux(t, e.ID, r)
				case fwcatalog.Windows:
					checkWindows(t, e.ID, r)
				}
			}
		}
	}
}

func checkLinux(t *testing.T, id string, r fwcatalog.Rule) {
	t.Helper()
	if r.Protocol == fwcatalog.ICMP || r.Protocol == fwcatalog.ICMPv6 {
		// A library ICMP rule names the one type it knows, and the Linux rule must hold it on every backend that has
		// ICMP rules. ufw has none (its rules are tcp, udp or any), and refuses.
		if r.Port != "" || r.ICMPType != fwcatalog.EchoRequest {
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

func checkWindows(t *testing.T, id string, r fwcatalog.Rule) {
	t.Helper()
	tr := firewall.TemplateRule{Ensure: firewall.EnsurePresent, DisplayName: "Library " + id, Direction: "Inbound", Action: "Allow"}
	switch r.Protocol {
	case fwcatalog.TCP, fwcatalog.UDP:
		tr.Protocol = strings.ToUpper(r.Protocol)
		if slices.Contains(windowsKeywords, r.Port) && r.Protocol != fwcatalog.TCP {
			t.Errorf("%s: keyword %s needs tcp", id, r.Port)
		}
		// Keywords go through the module's own port check too (PortsPattern accepts RPC and RPCEPMap).
		tr.LocalPort = r.Port
	case fwcatalog.ICMP:
		tr.Protocol = "ICMPv4"
	case fwcatalog.ICMPv6:
		tr.Protocol = "ICMPv6"
	}
	c := firewall.Content{Rules: []firewall.TemplateRule{tr}}
	if err := c.Normalize(); err != nil {
		t.Errorf("%s %+v: %v", id, r, err)
	}
}
