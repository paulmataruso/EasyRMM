package linuxfw

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"net/netip"
	"os"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/agentreach"
)

// --- the server's check (GuardRule) ---

func TestGuardRule(t *testing.T) {
	eps := []agentreach.Endpoint{{Host: "203.0.113.10", Port: 443}, {Host: "mesh.example.com", Port: 4443}}
	addrs := []netip.Addr{netip.MustParseAddr("203.0.113.10"), netip.MustParseAddr("203.0.113.11")}
	cases := []struct {
		name string
		r    Rule
		cut  bool
	}{
		{"deny out 443 anywhere", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "443"}, true},
		{"reject out 443", Rule{Action: "reject", Direction: "out", Protocol: "tcp", Port: "443"}, true},
		{"deny out a range holding 443", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "400-500"}, true},
		{"deny out the mesh port", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "4443"}, true},
		{"deny out 443 to the server", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "443", Address: "203.0.113.10"}, true},
		{"deny out 443 to its subnet", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "443", Address: "203.0.113.0/24"}, true},
		{"deny out everything to the server", Rule{Action: "deny", Direction: "out", Protocol: "any", Address: "203.0.113.0/24"}, true},
		{"deny out udp 53", Rule{Action: "deny", Direction: "out", Protocol: "udp", Port: "53"}, true},
		{"deny out tcp 53", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "53"}, true},
		{"deny in the replies", Rule{Action: "deny", Direction: "in", Protocol: "tcp", Port: "32768-60999"}, true},
		{"deny in from the server", Rule{Action: "deny", Direction: "in", Protocol: "any", Address: "203.0.113.10"}, true},
		{"deny out 443 to another network", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "443", Address: "198.51.100.0/24"}, false},
		{"deny out 80", Rule{Action: "deny", Direction: "out", Protocol: "tcp", Port: "80"}, false},
		{"deny out udp 443 (QUIC)", Rule{Action: "deny", Direction: "out", Protocol: "udp", Port: "443"}, false},
		{"deny out 53 to one server", Rule{Action: "deny", Direction: "out", Protocol: "udp", Port: "53", Address: "198.51.100.9"}, false},
		{"deny in 8080", Rule{Action: "deny", Direction: "in", Protocol: "tcp", Port: "8080"}, false},
		{"deny in 3306 from anywhere", Rule{Action: "deny", Direction: "in", Protocol: "tcp", Port: "3306"}, false},
		{"allow out 443", Rule{Action: "allow", Direction: "out", Protocol: "tcp", Port: "443"}, false},
		{"allow in the replies", Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "32768-60999"}, false},
	}
	for _, tc := range cases {
		got := GuardRule(tc.r, eps, addrs)
		if (got != "") != tc.cut {
			t.Errorf("%s: reason %q, want cut=%v", tc.name, got, tc.cut)
		}
		if err := GuardErr(tc.r, eps, addrs); (err != nil) != tc.cut {
			t.Errorf("%s: err %v", tc.name, err)
		}
	}
}

func TestPortsOverlap(t *testing.T) {
	for spec, want := range map[string]bool{"443": false, "40000": true, "1000-33000": true, "1-100": false, "60999": true, "61000-65535": false, "x": false, "1-x": false} {
		if got := portsOverlap(spec, ephemeralLow, ephemeralHigh); got != want {
			t.Errorf("%s: %v", spec, got)
		}
	}
}

func TestServersReachTheScript(t *testing.T) {
	p := Params{Action: ActionRuleRemove, RuleID: "x", Servers: []string{"rmm.example.com:443", "[2001:db8::1]:8443"}}
	got := p.Args(300)
	if !slices.Equal(got, []string{"rule_remove", "id=x", "srv=rmm.example.com:443", "srv=[2001:db8::1]:8443", "time-limit=300"}) {
		t.Errorf("args %q", got)
	}
	s := &Service{}
	s.SetServerEndpoints([]agentreach.Endpoint{{Host: "rmm.example.com", Port: 443}})
	if a := s.serverArgs(); len(a) != 1 || a[0] != "rmm.example.com:443" {
		t.Errorf("%v", a)
	}
}

func TestResultCarriesTheRefusalCode(t *testing.T) {
	r, err := ParseResult(ResultPrefix + `{"action":"rule_remove","ok":false,"error":"x","code":"needed_rule","message":"","backend":"nftables","layer":"","active":true,"version":"","available":[],"persistent":null,"note":""}` + "\n")
	if err != nil || r.Code != CodeNeededRule {
		t.Fatalf("%+v %v", r, err)
	}
}

func TestAgentreachLookupIsUsedForNames(t *testing.T) {
	old := agentreach.Lookup
	defer func() { agentreach.Lookup = old }()
	agentreach.Lookup = func(context.Context, string) ([]string, error) { return []string{"203.0.113.10"}, nil }
	eps := []agentreach.Endpoint{{Host: "rmm.example.com", Port: 443}}
	if GuardRule(Rule{Action: "deny", Direction: "out", Protocol: "any", Address: "203.0.113.0/24"}, eps, agentreach.Addresses(eps)) == "" {
		t.Error("a name that resolves into the rule's range is not seen")
	}
}

// --- the script's own checks ---

func fp(text string) string {
	h := sha256.Sum256([]byte(text))
	return hex.EncodeToString(h[:])[:12]
}

// fakeNFTGuard is an nftables with one chain read from chain.txt next to it, so a test can change the
// firewall between the list the operator saw and the removal.
const fakeNFTGuard = `
case "$1 $2" in
  "list tables") echo "table inet filter" ;;
  "--version ") echo "nftables v1.0.9" ;;
  "-a list") [ "$3" = chain ] && cat "$(dirname "$0")/chain.txt" ;;
esac
exit 0`

const chainDrop = `table inet filter { # handle 1
	chain input { # handle 1
		type filter hook input priority filter; policy drop;
		ct state established,related accept # handle 4
		tcp dport 8080 accept # handle 5
		tcp dport 22 accept # handle 6
		iifname "lo" accept # handle 7
	}
}
`

func guardSandbox(t *testing.T, chain string) *sandbox {
	t.Helper()
	sb := newSandbox(t, map[string]string{"nft": fakeNFTGuard})
	if err := os.WriteFile(filepath.Join(sb.dir, "chain.txt"), []byte(chain), 0o600); err != nil {
		t.Fatal(err)
	}
	return sb
}

func TestScriptRemoveRefusesARuleThatChanged(t *testing.T) {
	sb := guardSandbox(t, chainDrop)
	// The operator saw "tcp dport 80 accept" at handle 5; the table was made again and handle 5 is another rule.
	r, calls := sb.run("rule_remove", "id=inet filter input 5 "+fp("tcp dport 80 accept"))
	if r.OK || r.Code != CodeRuleChanged || strings.Contains(calls, "nft delete") {
		t.Fatalf("%+v\n%s", r, calls)
	}
	// An id from before the fingerprint cannot be checked, so it is refused too.
	r, calls = sb.run("rule_remove", "id=inet filter input 5")
	if r.OK || r.Code != CodeRuleChanged || strings.Contains(calls, "nft delete") {
		t.Fatalf("%+v\n%s", r, calls)
	}
	// A handle that is gone.
	r, _ = sb.run("rule_remove", "id=inet filter input 99 "+fp("x"))
	if r.OK || r.Code != CodeRuleChanged {
		t.Fatalf("%+v", r)
	}
	// The rule the operator saw is removed.
	r, calls = sb.run("rule_remove", "id=inet filter input 5 "+fp("tcp dport 8080 accept"))
	if !r.OK || !strings.Contains(calls, "nft delete rule inet filter input handle 5") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}

func TestScriptRemoveRefusesWhatTheAgentDependsOn(t *testing.T) {
	sb := guardSandbox(t, chainDrop)
	for name, text := range map[string]string{
		"the established accept": "ct state established,related accept",
		"loopback":               `iifname "lo" accept`,
		"ssh":                    "tcp dport 22 accept",
	} {
		id := "inet filter input 4 " + fp(text)
		switch name {
		case "ssh":
			id = "inet filter input 6 " + fp(text)
		case "loopback":
			id = "inet filter input 7 " + fp(text)
		}
		r, calls := sb.run("rule_remove", "id="+id)
		if r.OK || r.Code != CodeNeededRule || strings.Contains(calls, "nft delete") {
			t.Errorf("%s: %+v\n%s", name, r, calls)
		}
	}
	// The same rule in a chain that accepts by default is not needed.
	open := strings.Replace(chainDrop, "policy drop", "policy accept", 1)
	sb = guardSandbox(t, open)
	r, calls := sb.run("rule_remove", "id=inet filter input 4 "+fp("ct state established,related accept"))
	if !r.OK || !strings.Contains(calls, "nft delete rule inet filter input handle 4") {
		t.Fatalf("an open chain: %+v\n%s", r, calls)
	}
}

func TestScriptRemoveRefusesTheAcceptThatLetsTheAgentOut(t *testing.T) {
	out := `table inet filter { # handle 1
	chain output { # handle 1
		type filter hook output priority filter; policy drop;
		tcp dport 443 accept # handle 8
		udp dport 53 accept # handle 9
		tcp dport 25 accept # handle 10
	}
}
`
	sb := guardSandbox(t, out)
	for h, text := range map[string]string{"8": "tcp dport 443 accept", "9": "udp dport 53 accept"} {
		r, calls := sb.run("rule_remove", "id=inet filter output "+h+" "+fp(text), "srv=rmm.example.com:443")
		if r.OK || r.Code != CodeNeededRule || strings.Contains(calls, "nft delete") {
			t.Errorf("%s: %+v\n%s", text, r, calls)
		}
	}
	r, calls := sb.run("rule_remove", "id=inet filter output 10 "+fp("tcp dport 25 accept"), "srv=rmm.example.com:443")
	if !r.OK || !strings.Contains(calls, "handle 10") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}

func TestScriptRefusesARuleThatBlocksTheAgent(t *testing.T) {
	sb := newSandbox(t, map[string]string{"nft": fakeNFT})
	deny := func(extra ...string) []string {
		return append([]string{"rule_add", "r-action=deny"}, extra...)
	}
	srv := "srv=203.0.113.10:443"
	for name, args := range map[string][]string{
		"deny out 443":             deny("r-dir=out", "r-proto=tcp", "r-port=443", srv),
		"reject out 443":           {"rule_add", "r-action=reject", "r-dir=out", "r-proto=tcp", "r-port=443", srv},
		"a range with 443":         deny("r-dir=out", "r-proto=tcp", "r-port=400-500", srv),
		"the server's subnet":      deny("r-dir=out", "r-proto=tcp", "r-port=443", "r-addr=203.0.113.0/24", srv),
		"all traffic to it":        deny("r-dir=out", "r-proto=any", "r-addr=203.0.113.10", srv),
		"dns":                      deny("r-dir=out", "r-proto=udp", "r-port=53", srv),
		"a custom server port":     deny("r-dir=out", "r-proto=tcp", "r-port=8443", "srv=203.0.113.10:8443"),
		"the replies":              deny("r-dir=in", "r-proto=tcp", "r-port=32768-60999", srv),
		"an IPv6 server":           deny("r-dir=out", "r-proto=any", "r-addr=2001:db8::/32", "srv=[2001:db8::10]:443"),
		"443 when no server given": deny("r-dir=out", "r-proto=tcp", "r-port=443"),
	} {
		r, calls := sb.run(args...)
		if r.OK || r.Code != CodeWouldCutAgent || strings.Contains(calls, "nft insert") || !strings.Contains(r.Error, "EasyRMM") {
			t.Errorf("%s: %+v\n%s", name, r, calls)
		}
	}
	for name, args := range map[string][]string{
		"another network":   deny("r-dir=out", "r-proto=tcp", "r-port=443", "r-addr=198.51.100.0/24", srv),
		"port 80":           deny("r-dir=out", "r-proto=tcp", "r-port=80", srv),
		"QUIC":              deny("r-dir=out", "r-proto=udp", "r-port=443", srv),
		"dns of one server": deny("r-dir=out", "r-proto=udp", "r-port=53", "r-addr=198.51.100.9", srv),
		"another IPv6 net":  deny("r-dir=out", "r-proto=any", "r-addr=2001:db9::/32", "srv=[2001:db8::10]:443"),
		"inbound 8080":      deny("r-dir=in", "r-proto=tcp", "r-port=8080", srv),
		"an allow":          {"rule_add", "r-action=allow", "r-dir=out", "r-proto=tcp", "r-port=443", srv},
	} {
		r, calls := sb.run(args...)
		if !r.OK || !strings.Contains(calls, "nft insert rule") {
			t.Errorf("%s: %+v\n%s", name, r, calls)
		}
	}
}

func TestScriptRefusesAServerNameThatResolvesIntoTheRule(t *testing.T) {
	sb := newSandbox(t, map[string]string{"nft": fakeNFT, "getent": `echo "203.0.113.10 STREAM rmm.example.com"`})
	r, calls := sb.run("rule_add", "r-action=deny", "r-dir=out", "r-proto=any", "r-addr=203.0.113.0/24", "srv=rmm.example.com:443")
	if r.OK || r.Code != CodeWouldCutAgent || strings.Contains(calls, "nft insert") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}

func TestScriptRefusesABlockOfTheAgentsLiveConnection(t *testing.T) {
	// No srv words (an older server): the agent's own connection is what counts.
	sb := newSandbox(t, map[string]string{"nft": fakeNFT, "ss": `echo '0 0 10.0.0.5:51234 198.51.100.77:8443 users:(("easyrmm-agent",pid=811,fd=7))'`})
	r, calls := sb.run("rule_add", "r-action=deny", "r-dir=out", "r-proto=tcp", "r-port=8443", "r-addr=198.51.100.0/24")
	if r.OK || r.Code != CodeWouldCutAgent || strings.Contains(calls, "nft insert") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}

func TestScriptTemplateApplyRefusesBeforeChangingAnything(t *testing.T) {
	sb := newSandbox(t, map[string]string{"nft": fakeNFT})
	r, calls := sb.run("template_apply", "mode=apply", "backend=nftables", "srv=203.0.113.10:443",
		"t-rule=allow|in|tcp|8080|||ok", "t-rule=deny|out|tcp|443|||bad")
	if r.OK || r.Code != CodeWouldCutAgent || strings.Contains(calls, "nft insert") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}

func TestScriptGuardsEveryRealSSHPort(t *testing.T) {
	// sshd -T fails (there is no privilege separation directory yet, as on a socket-activated Ubuntu), but ss sees
	// sshd listening on 2222 as well as 22. The old script fell back to port 22 and let 2222 be blocked.
	sb := newSandbox(t, map[string]string{"nft": fakeNFT,
		"sshd": `[ -d "$EASYRMM_FW_SSHD_RUN" ] || exit 255; echo "port 2222"; echo "port 22"`,
		"ss": `case "$*" in
  *-ltn*) echo 'LISTEN 0 128 0.0.0.0:2222 0.0.0.0:* users:(("sshd",pid=1,fd=3))'; echo 'LISTEN 0 128 [::]:22 [::]:* users:(("sshd",pid=1,fd=4))'; echo 'LISTEN 0 4096 0.0.0.0:443 0.0.0.0:* users:(("nginx",pid=2,fd=5))' ;;
esac
exit 0`})
	for _, port := range []string{"2222", "22", "2000-3000"} {
		r, calls := sb.run("rule_add", "r-action=deny", "r-dir=in", "r-proto=tcp", "r-port="+port)
		if r.OK || r.Code != "would_cut_ssh" || strings.Contains(calls, "nft insert") {
			t.Errorf("port %s: %+v\n%s", port, r, calls)
		}
	}
	if !strings.Contains(func() string {
		r, _ := sb.run("rule_add", "r-action=deny", "r-dir=in", "r-proto=tcp", "r-port=2222")
		return r.Error
	}(), "2222") {
		t.Error("the refusal does not name the real port")
	}
	r, calls := sb.run("rule_add", "r-action=deny", "r-dir=in", "r-proto=tcp", "r-port=3306")
	if !r.OK || !strings.Contains(calls, "nft insert rule") {
		t.Errorf("%+v\n%s", r, calls)
	}
}

func TestScriptReadsSSHPortsFromTheConfigurationAndTheSocket(t *testing.T) {
	// No ss: sshd -T (with the directory made) and ssh.socket's Listen lines.
	sb := newSandbox(t, map[string]string{"nft": fakeNFT,
		"sshd":      `[ -d "$EASYRMM_FW_SSHD_RUN" ] || exit 255; echo "port 2200"`,
		"systemctl": `echo "Listen=[::]:2300 (Stream)"; echo "Listen=0.0.0.0:2300 (Stream)"`})
	for _, port := range []string{"2200", "2300"} {
		r, calls := sb.run("rule_add", "r-action=deny", "r-dir=in", "r-proto=tcp", "r-port="+port)
		if r.OK || r.Code != "would_cut_ssh" || strings.Contains(calls, "nft insert") {
			t.Errorf("port %s: %+v\n%s", port, r, calls)
		}
	}
}

func TestScriptUFWRemoveKeepsSSHAndTheAgentOut(t *testing.T) {
	ufw := `
case "$1 $2" in
  "status ") echo "Status: active" ;;
  "status numbered")
    echo "Status: active"; echo
    echo "[ 1] 22/tcp                     ALLOW IN    10.0.0.0/8"
    echo "[ 2] 8080/tcp                   ALLOW IN    Anywhere"
    echo "[ 3] 443/tcp                    ALLOW OUT   Anywhere                   (out)"
    echo "[ 4] 25/tcp                     ALLOW OUT   Anywhere                   (out)" ;;
  "status verbose") echo "Status: active"; echo "Default: deny (incoming), deny (outgoing), disabled (routed)" ;;
  "version ") echo "ufw 0.36.2" ;;
esac
exit 0`
	sb := newSandbox(t, map[string]string{"ufw": ufw})
	for _, id := range []string{"22/tcp ALLOW IN 10.0.0.0/8", "443/tcp ALLOW OUT Anywhere (out)"} {
		r, calls := sb.run("rule_remove", "id="+id, "srv=rmm.example.com:443")
		if r.OK || r.Code != CodeNeededRule || strings.Contains(calls, "delete") {
			t.Errorf("%s: %+v\n%s", id, r, calls)
		}
	}
	for _, id := range []string{"8080/tcp ALLOW IN Anywhere", "25/tcp ALLOW OUT Anywhere (out)"} {
		r, calls := sb.run("rule_remove", "id="+id, "srv=rmm.example.com:443")
		if !r.OK || !strings.Contains(calls, "delete") {
			t.Errorf("%s: %+v\n%s", id, r, calls)
		}
	}
}

func TestScriptFirewalldRemoveKeepsSSH(t *testing.T) {
	fwd := `
case "$*" in
  "--state") echo running ;;
  "--version") echo 1.3.0 ;;
  "--get-default-zone") echo public ;;
  "--get-active-zones") echo public; echo "  interfaces: eth0" ;;
  "--zone=public --get-target") echo default ;;
  "--zone=public --list-services") echo "ssh dhcpv6-client" ;;
  "--zone=public --list-ports") echo "8080/tcp 2222/tcp" ;;
esac
exit 0`
	sb := newSandbox(t, map[string]string{"firewall-cmd": fwd, "sshd": `[ -d "$EASYRMM_FW_SSHD_RUN" ] || exit 255; echo "port 2222"`})
	for _, id := range []string{"public|service|ssh", "public|port|2222/tcp"} {
		r, calls := sb.run("rule_remove", "id="+id)
		if r.OK || r.Code != CodeNeededRule || strings.Contains(calls, "--remove") {
			t.Errorf("%s: %+v\n%s", id, r, calls)
		}
	}
	r, calls := sb.run("rule_remove", "id=public|port|8080/tcp")
	if !r.OK || !strings.Contains(calls, "--remove-port=8080/tcp") {
		t.Errorf("%+v\n%s", r, calls)
	}
}

const fakeIPTablesClosed = `
case "$*" in
  "--version") echo "iptables v1.8.7 (legacy)" ;;
  "-S") echo "-P INPUT DROP"; echo "-A INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"; echo "-A INPUT -p tcp -m tcp --dport 8080 -j ACCEPT" ;;
  "-S INPUT") echo "-P INPUT DROP"; echo "-A INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT"; echo "-A INPUT -p tcp -m tcp --dport 8080 -j ACCEPT" ;;
esac
exit 0`

func TestScriptIptablesRemoveKeepsTheReplyRule(t *testing.T) {
	sb := newSandbox(t, map[string]string{"iptables": fakeIPTablesClosed})
	r, calls := sb.run("rule_remove", "id=v4 INPUT -m conntrack --ctstate RELATED,ESTABLISHED -j ACCEPT")
	if r.OK || r.Code != CodeNeededRule || strings.Contains(calls, " -D ") {
		t.Fatalf("%+v\n%s", r, calls)
	}
	r, calls = sb.run("rule_remove", "id=v4 INPUT -p tcp -m tcp --dport 8080 -j ACCEPT")
	if !r.OK || !strings.Contains(calls, " -D INPUT 2") {
		t.Fatalf("%+v\n%s", r, calls)
	}
}
