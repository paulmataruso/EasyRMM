package linuxfw

import (
	"crypto/sha256"
	"encoding/hex"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

// The form's fields are valid on the backends that have them and refused on the ones that do not.
func TestRuleCheckFields(t *testing.T) {
	base := Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "8080"}
	with := func(f func(*Rule)) Rule {
		r := base
		f(&r)
		return r
	}
	cases := []struct {
		name    string
		r       Rule
		backend string
		field   string // the field that must be refused; empty when the rule is valid
	}{
		{"plain", base, "nftables", ""},
		{"interface on nftables", with(func(r *Rule) { r.Interface = "ens192" }), "nftables", ""},
		{"interface on iptables", with(func(r *Rule) { r.Interface = "eth0.100" }), "iptables", ""},
		{"interface on ufw", with(func(r *Rule) { r.Interface = "eth0" }), "ufw", ""},
		{"interface on firewalld", with(func(r *Rule) { r.Interface = "eth0" }), "firewalld", "interface"},
		{"interface with a bad name", with(func(r *Rule) { r.Interface = "eth0; reboot" }), "nftables", "interface"},
		{"family ipv6", with(func(r *Rule) { r.Family = "ipv6" }), "nftables", ""},
		{"family that is not one", with(func(r *Rule) { r.Family = "ipx" }), "nftables", "family"},
		{"family and address disagree", with(func(r *Rule) { r.Family = "ipv6"; r.Address = "10.0.0.1" }), "nftables", "family"},
		{"icmp echo", Rule{Action: "allow", Direction: "in", Protocol: "icmp", ICMPType: "echo-request"}, "nftables", ""},
		{"icmp without a type on iptables", Rule{Action: "allow", Direction: "in", Protocol: "icmp"}, "iptables", ""},
		{"icmp without a type on firewalld", Rule{Action: "allow", Direction: "in", Protocol: "icmp"}, "firewalld", "protocol"},
		{"icmp on ufw", Rule{Action: "allow", Direction: "in", Protocol: "icmp", ICMPType: "echo-request"}, "ufw", "protocol"},
		{"icmp with a port", Rule{Action: "allow", Direction: "in", Protocol: "icmp", Port: "22"}, "nftables", "port"},
		{"icmp type on tcp", with(func(r *Rule) { r.ICMPType = "echo-request" }), "nftables", "icmpType"},
		{"unknown icmp type", Rule{Action: "allow", Direction: "in", Protocol: "icmp", ICMPType: "nope"}, "nftables", "icmpType"},
		{"icmpv6 with an ipv4 address", Rule{Action: "allow", Direction: "in", Protocol: "icmpv6", Address: "10.0.0.1"}, "nftables", "address"},
		{"icmp for ipv6", Rule{Action: "allow", Direction: "in", Protocol: "icmp", Family: "ipv6"}, "nftables", "family"},
		{"limit on ufw", with(func(r *Rule) { r.Action = "limit" }), "ufw", ""},
		{"limit on nftables", with(func(r *Rule) { r.Action = "limit" }), "nftables", "action"},
		{"limit outbound", with(func(r *Rule) { r.Action = "limit"; r.Direction = "out" }), "ufw", "action"},
		{"service on firewalld", Rule{Action: "allow", Direction: "in", Protocol: "any", Service: "http"}, "firewalld", ""},
		{"profile on ufw", Rule{Action: "allow", Direction: "in", Protocol: "any", Service: "Nginx Full"}, "ufw", ""},
		{"service on nftables", Rule{Action: "allow", Direction: "in", Protocol: "any", Service: "http"}, "nftables", "service"},
		{"service with a port", Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "80", Service: "http"}, "firewalld", "service"},
		{"service outbound", Rule{Action: "allow", Direction: "out", Protocol: "any", Service: "http"}, "ufw", "direction"},
		{"any protocol with only an interface", Rule{Action: "allow", Direction: "in", Protocol: "any", Interface: "ens192"}, "nftables", ""},
		{"any protocol with nothing", Rule{Action: "allow", Direction: "in", Protocol: "any"}, "nftables", "address"},
		{"zone on firewalld", with(func(r *Rule) { r.Zone = "dmz" }), "firewalld", ""},
		{"zone on nftables", with(func(r *Rule) { r.Zone = "dmz" }), "nftables", "zone"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			f := apperr.Fields{}
			r := c.r
			r.Check(f, "", c.backend)
			if c.field == "" {
				if len(f) != 0 {
					t.Fatalf("refused: %v", f)
				}
				return
			}
			if f[c.field] == "" {
				t.Fatalf("%s was not refused: %v", c.field, f)
			}
		})
	}
}

// Rules with none of the newer fields keep the words they always had, so a template saved earlier and the rules a
// computer holds still match.
func TestRuleWordsAndArgsKeepTheirOldForm(t *testing.T) {
	old := Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8", Comment: "ssh"}
	if got := old.word(); got != "allow|in|tcp|22|10.0.0.0/8||ssh" {
		t.Errorf("word %q", got)
	}
	if got := old.args(); len(got) != 7 {
		t.Errorf("args %q", got)
	}
	n := old
	n.Interface, n.Family, n.ICMPType, n.Service = "ens192", "ipv4", "echo-request", ""
	if got := n.word(); got != "allow|in|tcp|22|10.0.0.0/8||ssh|ipv4|ens192||echo-request" {
		t.Errorf("new word %q", got)
	}
	got := n.args()
	for _, want := range []string{"r-family=ipv4", "r-iface=ens192", "r-icmp=echo-request"} {
		if !slices.Contains(got, want) {
			t.Errorf("args %q lack %s", got, want)
		}
	}
	if slices.Contains(got, "r-service=") {
		t.Errorf("an empty service is sent: %q", got)
	}
}

func TestParamsForReplaceAndChanges(t *testing.T) {
	check := func(p Params) map[string]string {
		f := apperr.Fields{}
		p.Check(f)
		return fieldsOf(t, f)
	}
	rule := &Rule{Action: "allow", Protocol: "tcp", Port: "8080"}
	if got := check(Params{Action: ActionRuleReplace, RuleID: "22/tcp ALLOW IN Anywhere", Rule: rule}); got != nil {
		t.Errorf("a valid replace: %v", got)
	}
	if len(check(Params{Action: ActionRuleReplace, Rule: rule})) == 0 || len(check(Params{Action: ActionRuleReplace, RuleID: "x"})) == 0 {
		t.Error("a replace needs the old rule's id and the new rule")
	}
	if len(check(Params{Action: ActionChangeKeep})) == 0 {
		t.Error("a keep needs the change's operation ID")
	}
	op := uuid.MustParse("0a1b2c3d-0000-4000-8000-000000000001")
	p := Params{Action: ActionRuleReplace, RuleID: "x", Rule: rule, OpID: op, Window: ForeignWindow}
	args := p.Args(300)
	if args[0] != "rule_replace" || !slices.Contains(args, "id=x") || !slices.Contains(args, "op="+op.String()) || !slices.Contains(args, "window=180") {
		t.Errorf("args %q", args)
	}
	if got := (Params{Action: ActionChangeStatus, OpID: op}).Args(120); !slices.Equal(got[:2], []string{"change_status", "op=" + op.String()}) {
		t.Errorf("status args %q", got)
	}
}

// What the script says of the change it opened is read back.
func TestParseResultCarriesTheChangeAndChoices(t *testing.T) {
	out := ResultPrefix + `{"action":"rules","ok":true,"error":"","message":"","backend":"firewalld","layer":"","active":true,"version":"1.3","available":["firewalld"],"persistent":null,"note":"",` +
		`"rules":[],"chains":[],"appProfiles":[],"zones":[{"name":"public","default":true,"active":true}],"services":["ssh","http"],` +
		`"interfaces":[{"name":"ens192","state":"up","addresses":["10.0.0.5/24"]}],` +
		`"change":{"opId":"0a1b2c3d-0000-4000-8000-000000000001","state":"armed","deadline":"2026-12-06T01:00:00Z","detail":""}}` + "\n"
	r, err := ParseResult(out)
	if err != nil || len(r.Zones) != 1 || !r.Zones[0].Default || len(r.Services) != 2 || r.Interfaces[0].Name != "ens192" || r.Change == nil || r.Change.State != "armed" {
		t.Fatalf("%+v, %v", r, err)
	}
}

// The script's keys for rules without the newer fields are what they were before (a pinned value), and a rule
// with a newer field has a key of its own.
func TestScriptKeysAreStable(t *testing.T) {
	fakeNFT := `
case "$1 $2" in
  "list tables") echo "table inet easyrmm_fw" ;;
  "--version ") echo "nftables v1.0.9" ;;
  "list table") case "$3 $4" in "inet easyrmm_fw") exit 0 ;; *) exit 1 ;; esac ;;
esac
exit 0`
	sb := newSandbox(t, map[string]string{"nft": fakeNFT})
	_, calls := sb.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=22", "r-addr=10.0.0.0/8")
	if !strings.Contains(calls, "easyrmm:") || !strings.Contains(calls, `nft insert rule inet easyrmm_fw input ip saddr 10.0.0.0/8 tcp dport 22 accept comment "easyrmm:`) {
		t.Fatalf("calls:\n%s", calls)
	}
	// a=allow d=in p=tcp n=22 s=10.0.0.0/8 z= (the key before the newer fields existed)
	pin := func(text string) string { return "easyrmm:" + text }
	_, calls = sb.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8443", "r-addr=10.0.0.0/8")
	if !strings.Contains(calls, pin("d3f0686a8f55")) {
		t.Errorf("the key of an old-form rule changed:\n%s", calls)
	}
	_, calls = sb.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8443", "r-addr=10.0.0.0/8", "r-iface=ens192")
	if strings.Contains(calls, pin("d3f0686a8f55")) || !strings.Contains(calls, `iifname "ens192" ip saddr 10.0.0.0/8 tcp dport 8443 accept`) {
		t.Errorf("a rule with an interface shares the old key or lacks it:\n%s", calls)
	}
}

// Each backend gets the new fields in its own words.
func TestScriptWritesTheNewFields(t *testing.T) {
	nft := `
case "$1 $2" in
  "list tables") echo "table inet easyrmm_fw" ;;
  "--version ") echo "nftables v1.0.9" ;;
  "list table") case "$3 $4" in "inet easyrmm_fw") exit 0 ;; *) exit 1 ;; esac ;;
esac
exit 0`
	sb := newSandbox(t, map[string]string{"nft": nft})
	for _, c := range []struct {
		args []string
		want string
	}{
		{[]string{"r-proto=icmp", "r-icmp=echo-request", "r-action=allow"}, "icmp type echo-request accept"},
		{[]string{"r-proto=icmpv6", "r-action=allow"}, "meta l4proto ipv6-icmp accept"},
		{[]string{"r-proto=icmp", "r-action=allow"}, "ip protocol icmp accept"},
		{[]string{"r-proto=tcp", "r-port=8080", "r-family=ipv6", "r-action=deny"}, "meta nfproto ipv6 tcp dport 8080 drop"},
		{[]string{"r-proto=any", "r-iface=ens192", "r-action=allow"}, `iifname "ens192" accept`},
	} {
		_, calls := sb.run(append([]string{"rule_add", "r-dir=in"}, c.args...)...)
		if !strings.Contains(calls, c.want) {
			t.Errorf("%v: want %q in\n%s", c.args, c.want, calls)
		}
	}
	// A rule for everything on an interface cuts off the agents, and is refused.
	r, calls := sb.run("rule_add", "r-dir=in", "r-proto=any", "r-iface=ens192", "r-action=deny")
	if r.OK || r.Code != CodeWouldCutAgent || strings.Contains(calls, "nft insert") {
		t.Errorf("a deny of an interface: %+v\n%s", r, calls)
	}

	ufw := newSandbox(t, map[string]string{"ufw": fakeUFW})
	_, calls = ufw.run("rule_add", "r-action=limit", "r-dir=in", "r-proto=tcp", "r-port=2222", "r-iface=eth0")
	if !strings.Contains(calls, "ufw limit in on eth0 from any to any port 2222 proto tcp") {
		t.Errorf("ufw limit:\n%s", calls)
	}
	_, calls = ufw.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=any", "r-service=Nginx Full", "r-addr=10.0.0.0/8")
	if !strings.Contains(calls, "ufw allow in from 10.0.0.0/8 to any app Nginx Full") {
		t.Errorf("ufw profile:\n%s", calls)
	}
	r, calls = ufw.run("rule_add", "r-action=deny", "r-dir=in", "r-proto=any", "r-service=OpenSSH")
	if r.OK || r.Code != "would_cut_ssh" || strings.Contains(calls, "ufw deny") {
		t.Errorf("a deny of the ssh profile: %+v\n%s", r, calls)
	}
	r, _ = ufw.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=icmp")
	if r.OK {
		t.Errorf("icmp on ufw: %+v", r)
	}

	fwd := newSandbox(t, map[string]string{"firewall-cmd": `
case "$*" in
  "--state") echo running ;;
  "--version") echo 1.3.4 ;;
  "--get-zones") echo "public dmz" ;;
  "--get-default-zone") echo public ;;
esac
exit 0`})
	_, calls = fwd.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=any", "r-service=http", "r-zone=dmz")
	if !strings.Contains(calls, "--permanent --zone=dmz --add-service=http") {
		t.Errorf("firewalld service:\n%s", calls)
	}
	_, calls = fwd.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=icmp", "r-icmp=echo-request")
	if !strings.Contains(calls, `--add-rich-rule=rule family="ipv4" icmp-type name="echo-request" accept`) {
		t.Errorf("firewalld icmp:\n%s", calls)
	}
	_, calls = fwd.run("rule_add", "r-action=deny", "r-dir=in", "r-proto=tcp", "r-port=8080", "r-family=ipv6")
	if !strings.Contains(calls, `rule family="ipv6" port port="8080" protocol="tcp" drop`) {
		t.Errorf("firewalld family:\n%s", calls)
	}
}

// Replacing a rule puts the new one in the old one's place, in the backend's own way.
func TestScriptReplacesInPlace(t *testing.T) {
	nft := `
case "$1 $2" in
  "list tables") echo "table inet filter" ;;
  "--version ") echo "nftables v1.0.9" ;;
  "-a list") case "$*" in *"chain inet filter input"*)
    printf 'table inet filter {\n\tchain input {\n\t\ttcp dport 3306 accept # handle 7\n\t}\n}\n' ;; esac ;;
esac
exit 0`
	sb := newSandbox(t, map[string]string{"nft": nft})
	live := "tcp dport 3306 accept"
	id := "inet filter input 7 " + fingerprintOf(live)
	r, calls := sb.run("rule_replace", "id="+id, "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=3307", "r-addr=10.0.0.0/8")
	if !r.OK || !strings.Contains(calls, "nft replace rule inet filter input handle 7 ip saddr 10.0.0.0/8 tcp dport 3307 accept") {
		t.Fatalf("nft replace: %+v\n%s", r, calls)
	}
	// A rule that is not the one that was listed is not touched.
	r, calls = sb.run("rule_replace", "id=inet filter input 7 000000000000", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=3307", "r-addr=10.0.0.0/8")
	if r.OK || r.Code != CodeRuleChanged || strings.Contains(calls, "nft replace") {
		t.Errorf("a stale fingerprint: %+v\n%s", r, calls)
	}
	// It stays in its own direction.
	r, calls = sb.run("rule_replace", "id="+id, "r-action=allow", "r-dir=out", "r-proto=tcp", "r-port=3307", "r-addr=10.0.0.0/8")
	if r.OK || strings.Contains(calls, "nft replace") {
		t.Errorf("a rule moved to another chain: %+v\n%s", r, calls)
	}

	ufw := newSandbox(t, map[string]string{"ufw": fakeUFW})
	r, calls = ufw.run("rule_replace", "id=443/tcp ALLOW IN Anywhere", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8443")
	// The new rule goes in at the old one's number, then the old rule and its IPv6 twin go (higher number first).
	if !r.OK || !strings.Contains(calls, "ufw insert 2 allow in 8443/tcp") || !strings.Contains(calls, "ufw --force delete 3\nufw --force delete 2\n") {
		t.Errorf("ufw replace: %+v\n%s", r, calls)
	}

	fwd := newSandbox(t, map[string]string{"firewall-cmd": `
case "$*" in
  "--state") echo running ;;
  "--version") echo 1.3.4 ;;
  "--get-zones") echo "public dmz" ;;
  "--get-default-zone") echo public ;;
  *"--query-port=8080/tcp"*) echo yes ;;
esac
exit 0`})
	r, calls = fwd.run("rule_replace", "id=public|port|8080/tcp", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8081", "r-zone=public")
	add := strings.Index(calls, "--add-port=8081/tcp")
	rm := strings.Index(calls, "--remove-port=8080/tcp")
	if !r.OK || add < 0 || rm < 0 || add > rm {
		t.Errorf("firewalld replace adds the new rule first and then removes the old: %+v\n%s", r, calls)
	}
}

// firewalld's two layers must agree about a rule before it is edited.
func TestScriptRefusesAnEditWhenTheLayersDiffer(t *testing.T) {
	fwd := newSandbox(t, map[string]string{"firewall-cmd": `
case "$*" in
  "--state") echo running ;;
  "--version") echo 1.3.4 ;;
  "--get-zones") echo "public" ;;
  "--get-default-zone") echo public ;;
  "--permanent --zone=public --query-port=8080/tcp") echo no ;;
  "--zone=public --query-port=8080/tcp") echo yes ;;
esac
exit 0`})
	for _, args := range [][]string{
		{"rule_remove", "id=public|port|8080/tcp"},
		{"rule_replace", "id=public|port|8080/tcp", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8081"},
	} {
		r, calls := fwd.run(args...)
		if r.OK || r.Code != "runtime_differs" || strings.Contains(calls, "--remove-port") || strings.Contains(calls, "--add-port") {
			t.Errorf("%s: %+v\n%s", args[0], r, calls)
		}
	}
}

// A replacement of a rule the agents or SSH depend on keeps what the rule did, or is refused.
func TestScriptReplaceKeepsWhatARuleDid(t *testing.T) {
	nft := `
case "$1 $2" in
  "list tables") echo "table inet filter" ;;
  "--version ") echo "nftables v1.0.9" ;;
  "-a list") case "$*" in *"chain inet filter input"*)
    printf 'table inet filter {\n\tchain input {\n\t\ttype filter hook input priority 0; policy drop;\n\t\ttcp dport 22 accept # handle 7\n\t}\n}\n' ;; esac ;;
esac
exit 0`
	sb := newSandbox(t, map[string]string{"nft": nft})
	id := "inet filter input 7 " + fingerprintOf("tcp dport 22 accept")
	for name, c := range map[string]struct {
		args []string
		ok   bool
	}{
		"a narrower address, still ssh": {[]string{"r-action=allow", "r-proto=tcp", "r-port=22", "r-addr=10.0.0.0/8"}, true},
		"another port":                  {[]string{"r-action=allow", "r-proto=tcp", "r-port=2222"}, false},
		"a deny":                        {[]string{"r-action=deny", "r-proto=tcp", "r-port=22", "r-addr=10.0.0.0/8"}, false},
	} {
		r, calls := sb.run(append([]string{"rule_replace", "id=" + id, "r-dir=in"}, c.args...)...)
		replaced := strings.Contains(calls, "nft replace")
		if r.OK != c.ok || replaced != c.ok || (!c.ok && r.Code != CodeNeededRule && r.Code != "would_cut_ssh") {
			t.Errorf("%s: %+v\n%s", name, r, calls)
		}
	}
}

// fingerprintOf is the script's name for a rule's text (the last word of an nftables rule id).
func fingerprintOf(text string) string {
	sum := sha256.Sum256([]byte(text))
	return hex.EncodeToString(sum[:])[:12]
}

// The ports sshd really uses come with the rules, for the library's SSH entry. A computer with no sshd reports none:
// the console never offers 22 as a guess (the safety checks still assume it).
func TestScriptReportsTheSSHPortsItFinds(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW})
	r, _ := sb.run("rules", "time-limit=120")
	if !r.OK || r.SSHPorts == nil || len(r.SSHPorts) != 0 {
		t.Fatalf("no sshd should report no ports: %+v", r.SSHPorts)
	}
	sb = newSandbox(t, map[string]string{"ufw": fakeUFW, "sshd": `printf 'port 2222\nport 22\nlistenaddress 0.0.0.0\n'`})
	r, _ = sb.run("rules", "time-limit=120")
	if !r.OK || !slices.Equal(r.SSHPorts, []string{"22", "2222"}) {
		t.Fatalf("sshd -T ports: %+v", r.SSHPorts)
	}
}

func TestParseResultChecksTheSSHPorts(t *testing.T) {
	line := func(ports string) string {
		return ResultPrefix + `{"action":"rules","ok":true,"error":"","message":"","backend":"ufw","layer":"","active":true,"version":"","available":["ufw"],"persistent":null,"note":"",` +
			`"rules":[],"chains":[],"appProfiles":[],"zones":[],"services":[],"interfaces":[],"sshPorts":` + ports + "}\n"
	}
	if r, err := ParseResult(line(`["22","2222"]`)); err != nil || !slices.Equal(r.SSHPorts, []string{"22", "2222"}) {
		t.Fatalf("%+v, %v", r, err)
	}
	for _, bad := range []string{`["0"]`, `["70000"]`, `["ssh"]`, `["22; rm"]`} {
		if _, err := ParseResult(line(bad)); err == nil {
			t.Errorf("accepted %s", bad)
		}
	}
}
