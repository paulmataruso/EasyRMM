package linuxfw

import (
	"os"
	"reflect"
	"strings"
	"testing"
)

// Each case is a rule as the firewall lists it and the fields the form shows for it. A rule that is not editable
// has a reason.
func TestDescribe(t *testing.T) {
	cases := []struct {
		name, backend, section, id, raw string
		want                            *Rule
		owner                           string
		why                             string
	}{
		{name: "nft ours", backend: "nftables", section: "inet easyrmm_fw input",
			raw:  `ip saddr 10.0.0.0/8 tcp dport 22 accept comment "easyrmm:0123456789ab ssh from lan"`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8", Comment: "ssh from lan"}, owner: OwnerEasyRMM},
		{name: "nft policy", backend: "nftables", section: "inet easyrmm_fw input",
			raw:  `tcp dport 443 accept comment "easyrmm:policy:0123abcd web"`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "443", Comment: "web"}, owner: OwnerPolicy},
		{name: "nft foreign counter", backend: "nftables", section: "inet filter input",
			raw:  `tcp dport 80 counter packets 12 bytes 700 drop`,
			want: &Rule{Action: "deny", Direction: "in", Protocol: "tcp", Port: "80"}, owner: OwnerOther},
		{name: "nft interface and echo", backend: "nftables", section: "ip filter input",
			raw:  `iifname "eth0" icmp type echo-request accept`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "icmp", ICMPType: "echo-request", Interface: "eth0", Family: "ipv4"}, owner: OwnerOther},
		{name: "nft out", backend: "nftables", section: "inet filter output",
			raw:  `ip6 daddr 2001:db8::/32 udp dport 53 reject`,
			want: &Rule{Action: "reject", Direction: "out", Protocol: "udp", Port: "53", Address: "2001:db8::/32"}, owner: OwnerOther},
		{name: "nft loopback", backend: "nftables", section: "inet filter input", raw: `iifname "lo" accept`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "any", Interface: "lo"}, owner: OwnerOther},
		{name: "nft state", backend: "nftables", section: "inet filter input", raw: `ct state established,related accept`, owner: OwnerOther, why: whyShape},
		{name: "nft set", backend: "nftables", section: "inet filter input", raw: `tcp dport { 22, 80 } accept`, owner: OwnerOther, why: whyShape},
		{name: "nft forward", backend: "nftables", section: "inet filter forward", raw: `accept`, owner: OwnerOther, why: whyChain},
		{name: "ipt", backend: "iptables", section: "v4 filter INPUT",
			raw:  `INPUT -s 10.0.0.0/8 -p tcp -m tcp --dport 22 -m comment --comment "easyrmm:0123456789ab" -j ACCEPT`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8"}, owner: OwnerEasyRMM},
		{name: "ipt range host", backend: "iptables", section: "v6 filter INPUT", raw: `INPUT -i eth1 -p udp -m udp --dport 8000:8100 -j DROP`,
			want: &Rule{Action: "deny", Direction: "in", Protocol: "udp", Port: "8000-8100", Interface: "eth1", Family: "ipv6"}, owner: OwnerOther},
		{name: "ipt reject", backend: "iptables", section: "v4 filter OUTPUT", raw: `OUTPUT -d 192.0.2.7/32 -j REJECT --reject-with icmp-port-unreachable`,
			want: &Rule{Action: "reject", Direction: "out", Protocol: "any", Address: "192.0.2.7"}, owner: OwnerOther},
		{name: "ipt state", backend: "iptables", section: "v4 filter INPUT", raw: `INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT`, owner: OwnerOther, why: whyShape},
		{name: "ipt custom chain", backend: "iptables", section: "v4 filter ufw-user-input", raw: `ufw-user-input -p tcp -j ACCEPT`, owner: OwnerOther, why: whyChain},
		{name: "ufw port", backend: "ufw", raw: `22/tcp ALLOW IN 10.0.0.0/8`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8"}},
		{name: "ufw v6 twin", backend: "ufw", raw: `443/tcp (v6) ALLOW IN Anywhere (v6)`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "443", Family: "ipv6"}},
		{name: "ufw limit", backend: "ufw", raw: `22/tcp LIMIT IN Anywhere`,
			want: &Rule{Action: "limit", Direction: "in", Protocol: "tcp", Port: "22"}},
		{name: "ufw profile", backend: "ufw", raw: `OpenSSH ALLOW IN Anywhere`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "any", Service: "OpenSSH"}},
		{name: "ufw out", backend: "ufw", raw: `192.0.2.9 443/tcp ALLOW OUT Anywhere`,
			want: &Rule{Action: "allow", Direction: "out", Protocol: "tcp", Port: "443", Address: "192.0.2.9"}},
		{name: "ufw comment and out suffix", backend: "ufw", raw: `192.0.2.9 61043/tcp ALLOW OUT Anywhere (out) # fw2 note`,
			want: &Rule{Action: "allow", Direction: "out", Protocol: "tcp", Port: "61043", Address: "192.0.2.9", Comment: "fw2 note"}},
		{name: "ufw out to an address", backend: "ufw", raw: `192.0.2.9 ALLOW OUT Anywhere (out)`,
			want: &Rule{Action: "allow", Direction: "out", Protocol: "any", Address: "192.0.2.9"}},
		{name: "ufw routed", backend: "ufw", raw: `Anywhere ALLOW FWD 10.0.0.0/8`, why: "The form changes rules for traffic to and from this computer, not routed traffic."},
		{name: "ufw two addresses", backend: "ufw", raw: `10.0.0.1 22/tcp ALLOW IN 10.0.0.0/8`, why: whyShape},
		{name: "nft two interfaces", backend: "nftables", section: "inet filter input", raw: `iifname "a" iifname "b" accept`, why: whyShape},
		{name: "nft source port", backend: "nftables", section: "inet filter input", raw: `tcp sport 22 accept`, why: whyShape},
		{name: "nft protocol twice", backend: "nftables", section: "inet filter input", raw: `tcp dport 22 udp dport 53 accept`, why: whyShape},
		{name: "nft l4proto", backend: "nftables", section: "inet filter input", raw: `meta l4proto ipv6-icmp accept`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "icmpv6"}, owner: OwnerOther},
		{name: "nft nfproto", backend: "nftables", section: "inet filter input", raw: `meta nfproto ipv6 tcp dport 22 drop`,
			want: &Rule{Action: "deny", Direction: "in", Protocol: "tcp", Port: "22", Family: "ipv6"}, owner: OwnerOther},
		{name: "nft no verdict", backend: "nftables", section: "inet filter input", raw: `tcp dport 22`, why: whyShape},
		{name: "ipt number", backend: "iptables", section: "v6 filter INPUT", raw: `INPUT -p ipv6-icmp -m icmp6 --icmpv6-type 129 -j ACCEPT`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "icmpv6", ICMPType: "echo-reply", Family: "ipv6"}, owner: OwnerOther},
		{name: "ipt negated", backend: "iptables", section: "v4 filter INPUT", raw: `INPUT ! -s 10.0.0.0/8 -j DROP`, why: whyShape},
		{name: "ipt wildcard interface", backend: "iptables", section: "v4 filter INPUT", raw: `INPUT -i eth+ -j DROP`, why: whyShape},
		{name: "ipt other reject", backend: "iptables", section: "v4 filter INPUT", raw: `INPUT -p tcp -m tcp --dport 22 -j REJECT --reject-with tcp-reset`, why: whyShape},
		{name: "ipt jump to a chain", backend: "iptables", section: "v4 filter INPUT", raw: `INPUT -j ufw-before-input`, why: whyShape},
		{name: "fwd bad port", backend: "firewalld", id: "public|port|nope", why: whyShape},
		{name: "fwd bad kind", backend: "firewalld", id: "public|forward|x", why: whyShape},
		{name: "fwd bad id", backend: "firewalld", id: "public", why: whyShape},
		{name: "fwd rich without a verdict accepts", backend: "firewalld", id: "public|rich|" + `rule family="ipv4" source address="10.0.0.1"`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "any", Address: "10.0.0.1", Zone: "public"}},
		{name: "fwd rich not a rule", backend: "firewalld", id: "public|rich|" + `family="ipv4" accept`, why: whyShape},
		{name: "unknown backend", backend: "pf", why: whyShape},
		{name: "ufw iface", backend: "ufw", raw: `80/tcp on eth0 ALLOW IN Anywhere`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "80", Interface: "eth0"}},
		{name: "ufw both protocols", backend: "ufw", raw: `53 ALLOW IN Anywhere`, why: "The form shows one protocol per rule; this rule covers tcp and udp."},
		{name: "fwd port", backend: "firewalld", id: "public|port|8080/tcp", raw: "port 8080/tcp",
			want: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "8080", Zone: "public"}},
		{name: "fwd service", backend: "firewalld", id: "work|service|ssh", raw: "service ssh",
			want: &Rule{Action: "allow", Direction: "in", Protocol: "any", Service: "ssh", Zone: "work"}},
		{name: "fwd rich", backend: "firewalld", id: "public|rich|" + `rule family="ipv4" source address="10.0.0.0/8" port port="22" protocol="tcp" drop`,
			want: &Rule{Action: "deny", Direction: "in", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8", Zone: "public"}},
		{name: "fwd rich icmp", backend: "firewalld", id: "public|rich|" + `rule family="ipv6" icmp-type name="echo-request" accept`,
			want: &Rule{Action: "allow", Direction: "in", Protocol: "icmpv6", ICMPType: "echo-request", Zone: "public", Family: "ipv6"}},
		{name: "fwd rich log", backend: "firewalld", id: "public|rich|" + `rule family="ipv4" source address="10.0.0.1" log prefix="x" accept`, why: whyShape},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			e := RuleEntry{ID: c.id, Section: c.section, Raw: c.raw}
			if e.ID == "" {
				e.ID = c.raw
			}
			Describe(c.backend, &e)
			if c.want == nil {
				if e.Editable || e.Fields != nil || e.Why == "" || (c.why != "" && e.Why != c.why) {
					t.Fatalf("want not editable (%q), got %+v", c.why, e)
				}
				return
			}
			if !e.Editable || e.Why != "" {
				t.Fatalf("not editable: %+v", e)
			}
			if !reflect.DeepEqual(e.Fields, c.want) {
				t.Fatalf("fields\n got %+v\nwant %+v", *e.Fields, *c.want)
			}
			wantOwner := c.owner
			if wantOwner == "" {
				wantOwner = OwnerOther
			}
			if e.Owner != wantOwner {
				t.Fatalf("owner %q, want %q", e.Owner, wantOwner)
			}
		})
	}
}

// Every rule real computers listed is described as the form can or cannot show it, and what the form can show
// passes the form's own checks (so saving it unchanged is accepted).
func TestDescribeRealOutputs(t *testing.T) {
	b, err := os.ReadFile("testdata/real_rules.tsv")
	if err != nil {
		t.Fatal(err)
	}
	n := 0
	for _, line := range strings.Split(string(b), "\n") {
		if line == "" || strings.HasPrefix(line, "#") {
			continue
		}
		c := strings.Split(line, "\t")
		if len(c) != 5 {
			t.Fatalf("bad line %q", line)
		}
		e := RuleEntry{ID: c[2], Section: c[1], Raw: c[3]}
		if e.ID == "-" {
			e.ID = e.Raw
		}
		Describe(c[0], &e)
		n++
		if e.Editable != (c[4] == "yes") {
			t.Errorf("%s %q: editable %v (%s), want %s", c[0], c[3], e.Editable, e.Why, c[4])
			continue
		}
		if e.Editable && (e.Fields == nil || e.Why != "") || !e.Editable && e.Why == "" {
			t.Errorf("%s %q: %+v", c[0], c[3], e)
		}
	}
	if n < 25 {
		t.Errorf("only %d real rules", n)
	}
}
