package linuxfw

import (
	"os"
	"os/exec"
	"path/filepath"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
)

func fieldsOf(t *testing.T, f apperr.Fields) map[string]string {
	t.Helper()
	err := f.Err()
	if err == nil {
		return nil
	}
	e, ok := apperr.As(err)
	if !ok {
		t.Fatalf("not an app error: %v", err)
	}
	return e.Fields
}

func TestRuleCheck(t *testing.T) {
	for _, tc := range []struct {
		name    string
		rule    Rule
		backend string
		want    Rule
		bad     string // the field expected to be refused, or ""
	}{
		{"web", Rule{Action: "allow", Protocol: "tcp", Port: "443"}, "", Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "443"}, ""},
		{"range of one", Rule{Action: "deny", Direction: "out", Protocol: "udp", Port: "53-53"}, "ufw", Rule{Action: "deny", Direction: "out", Protocol: "udp", Port: "53"}, ""},
		{"masked", Rule{Action: "allow", Protocol: "tcp", Port: "22", Address: "10.1.2.3/8"}, "", Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8"}, ""},
		{"ipv6", Rule{Action: "allow", Protocol: "tcp", Port: "22", Address: "2001:db8::1"}, "", Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "22", Address: "2001:db8::1"}, ""},
		{"address only", Rule{Action: "deny", Protocol: "any", Address: "192.0.2.0/24"}, "", Rule{Action: "deny", Direction: "in", Protocol: "any", Address: "192.0.2.0/24"}, ""},
		{"zone", Rule{Action: "allow", Protocol: "tcp", Port: "80", Zone: "dmz"}, "firewalld", Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "80", Zone: "dmz"}, ""},
		{"bad action", Rule{Action: "permit", Protocol: "tcp", Port: "80"}, "", Rule{}, "action"},
		{"bad direction", Rule{Action: "allow", Direction: "sideways", Protocol: "tcp", Port: "80"}, "", Rule{}, "direction"},
		{"port 0", Rule{Action: "allow", Protocol: "tcp", Port: "0"}, "", Rule{}, "port"},
		{"port 70000", Rule{Action: "allow", Protocol: "tcp", Port: "70000"}, "", Rule{}, "port"},
		{"backwards range", Rule{Action: "allow", Protocol: "tcp", Port: "90-80"}, "", Rule{}, "port"},
		{"no port", Rule{Action: "allow", Protocol: "tcp"}, "", Rule{}, "port"},
		{"any with port", Rule{Action: "allow", Protocol: "any", Port: "80", Address: "10.0.0.1"}, "", Rule{}, "port"},
		{"any from anywhere", Rule{Action: "allow", Protocol: "any"}, "", Rule{}, "address"},
		{"bad address", Rule{Action: "allow", Protocol: "tcp", Port: "80", Address: "10.0.0.1; reboot"}, "", Rule{}, "address"},
		{"mapped address", Rule{Action: "allow", Protocol: "tcp", Port: "80", Address: "::ffff:10.0.0.1"}, "", Rule{}, "address"},
		{"outbound firewalld", Rule{Action: "allow", Direction: "out", Protocol: "tcp", Port: "80"}, "firewalld", Rule{}, "direction"},
		{"zone on ufw", Rule{Action: "allow", Protocol: "tcp", Port: "80", Zone: "dmz"}, "ufw", Rule{}, "zone"},
		{"bad zone", Rule{Action: "allow", Protocol: "tcp", Port: "80", Zone: "DMZ zone"}, "firewalld", Rule{}, "zone"},
		{"comment injection", Rule{Action: "allow", Protocol: "tcp", Port: "80", Comment: "x'; rm -rf /"}, "", Rule{}, "comment"},
		{"comment long", Rule{Action: "allow", Protocol: "tcp", Port: "80", Comment: strings.Repeat("a", 65)}, "", Rule{}, "comment"},
	} {
		t.Run(tc.name, func(t *testing.T) {
			r := tc.rule
			f := apperr.Fields{}
			r.Check(f, "", tc.backend)
			got := fieldsOf(t, f)
			if tc.bad == "" {
				if got != nil || r != tc.want {
					t.Fatalf("got %+v, %v; want %+v", r, got, tc.want)
				}
				return
			}
			if got[tc.bad] == "" {
				t.Fatalf("want %s refused, got %v", tc.bad, got)
			}
		})
	}
	// Names of nested fields carry their prefix.
	r := Rule{Action: "x", Protocol: "tcp", Port: "1"}
	f := apperr.Fields{}
	r.Check(f, "rules.3", "")
	if fieldsOf(t, f)["rules.3.action"] == "" {
		t.Error("nested field name")
	}
}

func TestParamsArgs(t *testing.T) {
	add := Params{Action: ActionRuleAdd, Rule: &Rule{Action: "allow", Direction: "in", Protocol: "tcp", Port: "8080", Address: "10.0.0.0/8", Comment: "web ui"}}
	want := []string{"rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8080", "r-addr=10.0.0.0/8", "r-zone=", "r-comment=web ui", "time-limit=300"}
	if got := add.Args(300); !slices.Equal(got, want) {
		t.Errorf("add args %q", got)
	}
	rm := Params{Action: ActionRuleRemove, RuleID: "inet filter input 12"}
	if got := rm.Args(300); !slices.Equal(got, []string{"rule_remove", "id=inet filter input 12", "time-limit=300"}) {
		t.Errorf("remove args %q", got)
	}
	tpl := Params{Action: ActionTemplateApply, Mode: ModeCheck, Backend: "ufw", Template: []Rule{
		{Action: "allow", Direction: "in", Protocol: "tcp", Port: "22", Address: "10.0.0.0/8"},
		{Action: "deny", Direction: "in", Protocol: "udp", Port: "161", Comment: "snmp"},
	}}
	want = []string{"template_apply", "mode=check", "backend=ufw", "t-rule=allow|in|tcp|22|10.0.0.0/8||", "t-rule=deny|in|udp|161|||snmp", "time-limit=120"}
	if got := tpl.Args(120); !slices.Equal(got, want) {
		t.Errorf("template args %q", got)
	}
	if got := string(tpl.payload()); !strings.Contains(got, `"action":"template_apply"`) || strings.Contains(got, "10.0.0.0") {
		t.Errorf("payload %s", got)
	}
}

func TestParamsCheck(t *testing.T) {
	for _, tc := range []struct {
		name string
		p    Params
		bad  string
	}{
		{"status", Params{Action: ActionStatus}, ""},
		{"unknown", Params{Action: "format"}, "action"},
		{"add without rule", Params{Action: ActionRuleAdd}, "rule"},
		{"add bad rule", Params{Action: ActionRuleAdd, Rule: &Rule{Action: "allow", Protocol: "tcp", Port: "x"}}, "rule.port"},
		{"remove", Params{Action: ActionRuleRemove, RuleID: "inet filter input 5"}, ""},
		{"remove empty", Params{Action: ActionRuleRemove}, "ruleId"},
		{"remove newline", Params{Action: ActionRuleRemove, RuleID: "a\nb"}, "ruleId"},
		{"remove long", Params{Action: ActionRuleRemove, RuleID: strings.Repeat("a", 601)}, "ruleId"},
		{"template bad mode", Params{Action: ActionTemplateApply, Mode: "yolo"}, "mode"},
		{"template check", Params{Action: ActionTemplateApply, Mode: ModeCheck}, ""},
	} {
		t.Run(tc.name, func(t *testing.T) {
			f := apperr.Fields{}
			tc.p.Check(f)
			got := fieldsOf(t, f)
			if (tc.bad == "") != (got == nil) || tc.bad != "" && got[tc.bad] == "" {
				t.Fatalf("got %v, want %q", got, tc.bad)
			}
		})
	}
}

func TestTemplateInputCheck(t *testing.T) {
	in := TemplateInput{OrganizationID: uuid.New(), Name: "  Web servers ", Backend: "ufw",
		Rules: []Rule{{Action: "allow", Protocol: "tcp", Port: "443"}}}
	f := apperr.Fields{}
	in.check(f)
	if got := fieldsOf(t, f); got != nil || in.Name != "Web servers" || in.Rules[0].Direction != "in" {
		t.Fatalf("%v %+v", got, in)
	}
	bad := TemplateInput{Name: "", Backend: "pf", Rules: []Rule{{Action: "allow", Protocol: "tcp", Port: "0"}}}
	f = apperr.Fields{}
	bad.check(f)
	got := fieldsOf(t, f)
	for _, k := range []string{"organizationId", "name", "backend", "rules.0.port"} {
		if got[k] == "" {
			t.Errorf("%s not refused: %v", k, got)
		}
	}
	many := TemplateInput{OrganizationID: uuid.New(), Name: "x", Backend: "ufw", Rules: make([]Rule, 65)}
	f = apperr.Fields{}
	many.check(f)
	if fieldsOf(t, f)["rules"] == "" {
		t.Error("65 rules accepted")
	}
}

func TestParseResult(t *testing.T) {
	good := `some output
` + ResultPrefix + `{"action":"rules","ok":true,"error":"","message":"2 rules","backend":"ufw","layer":"","active":true,"version":"ufw 0.36","available":["ufw"],"persistent":null,"note":"","rules":[{"id":"22/tcp ALLOW IN Anywhere","section":"ufw","raw":"22/tcp ALLOW IN Anywhere"}],"chains":[{"name":"default","table":"ufw","policy":"deny (incoming)"}],"appProfiles":["OpenSSH"]}
trailing noise
`
	r, err := ParseResult(good)
	if err != nil {
		t.Fatal(err)
	}
	if r.Backend != "ufw" || !r.Active || r.Rules == nil || len(*r.Rules) != 1 || (*r.Rules)[0].ID != "22/tcp ALLOW IN Anywhere" ||
		len(r.Profiles) != 1 || r.Persistent != nil || r.Template != nil {
		t.Errorf("%+v", r)
	}
	// The last result line wins.
	twice := ResultPrefix + `{"action":"status","ok":false,"backend":"none"}` + "\n" + good
	if r, err := ParseResult(twice); err != nil || r.Action != "rules" {
		t.Errorf("last line: %+v %v", r, err)
	}
	status := ResultPrefix + `{"action":"status","ok":true,"error":"","message":"","backend":"nftables","layer":"nftables","active":true,"version":"v","available":["nftables"],"persistent":null,"note":""}`
	if r, err := ParseResult(status); err != nil || r.Rules != nil {
		t.Errorf("status: %+v %v", r, err)
	}
	empty := ResultPrefix + `{"action":"rules","ok":true,"error":"","message":"","backend":"nftables","layer":"","active":true,"version":"","available":[],"persistent":null,"note":"","rules":[],"chains":[],"appProfiles":[]}`
	if r, err := ParseResult(empty); err != nil || r.Rules == nil || len(*r.Rules) != 0 {
		t.Errorf("empty list is not no list: %+v %v", r, err)
	}
	for name, in := range map[string]string{
		"none":         "no result here",
		"not json":     ResultPrefix + "{",
		"unknown key":  ResultPrefix + `{"action":"rules","backend":"ufw","surprise":1}`,
		"bad action":   ResultPrefix + `{"action":"reboot","backend":"ufw"}`,
		"bad backend":  ResultPrefix + `{"action":"rules","backend":"pf"}`,
		"rule no id":   ResultPrefix + `{"action":"rules","backend":"ufw","rules":[{"id":"","section":"","raw":"x"}]}`,
		"bad template": ResultPrefix + `{"action":"template_apply","backend":"ufw","template":{"mode":"x","items":[],"extras":[]}}`,
	} {
		if _, err := ParseResult(in); err == nil {
			t.Errorf("%s accepted", name)
		}
	}
	// Invalid UTF-8 from the computer is replaced, not fatal.
	if r, err := ParseResult(ResultPrefix + "{\"action\":\"status\",\"ok\":true,\"backend\":\"ufw\",\"version\":\"v\xff\"}"); err != nil || !strings.HasPrefix(r.Version, "v") {
		t.Errorf("invalid utf-8: %+v %v", r, err)
	}
}

func TestCompare(t *testing.T) {
	status, missing := compare(&TemplateResult{Items: []DriftItem{{Index: 0, Present: true}, {Index: 1, Present: true}}})
	if status != "in_sync" || missing != 0 {
		t.Errorf("%s %d", status, missing)
	}
	status, missing = compare(&TemplateResult{Items: []DriftItem{{Index: 0, Present: true}, {Index: 1}}})
	if status != "drifted" || missing != 1 {
		t.Errorf("%s %d", status, missing)
	}
	// An extra rule alone is drift too.
	status, missing = compare(&TemplateResult{Items: []DriftItem{{Present: true}}, Extras: []string{"0123456789ab"}})
	if status != "drifted" || missing != 0 {
		t.Errorf("%s %d", status, missing)
	}
}

// ---------------------------------------------------------- the script ---

// tools are what the script uses besides the firewalls, linked into a
// directory the script's search path is limited to.
var tools = []string{"sed", "tr", "grep", "awk", "cut", "head", "sha256sum", "sort", "mkdir", "mv", "chmod", "cat", "dirname", "env", "rm", "sleep", "setsid", "tail", "date"}

type sandbox struct {
	t   *testing.T
	dir string
	log string
	// rv puts stand-ins for the keep-or-revert library in front of the script (BASH_ENV), as the server's run
	// would have it: the real library is tested in internal/linuxrevert and against real computers.
	rv bool
	// full runs the script with the policy wizard's actions in it.
	full bool
}

// rvStub is the library's functions as far as the script uses them; what they were called with goes to $FAKE_LOG.rv.
const rvStub = `
rv_arm() { echo "rv_arm $*" >>"$FAKE_LOG.rv"; echo "RV_RESULT armed $1 4102444800"; }
rv_put() { echo "rv_put $*" >>"$FAKE_LOG.rv"; }
rv_record() { echo "rv_record $*" >>"$FAKE_LOG.rv"; }
rv_revert_now() { echo "rv_revert_now $*" >>"$FAKE_LOG.rv"; echo "RV_RESULT reverted $1"; }
rv_keep() { echo "rv_keep $*" >>"$FAKE_LOG.rv"; op=$1; shift; "$@"; echo "RV_RESULT kept $op"; }
rv_busy() { [ -f "$FAKE_LOG.busy" ] && { cat "$FAKE_LOG.busy"; return 0; }; return 1; }
`

// newSandbox makes a directory of the standard tools and an id that says
// root, plus the fake firewalls given by name and body.
func newSandbox(t *testing.T, fakes map[string]string) *sandbox {
	t.Helper()
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	dir := t.TempDir()
	for _, tool := range tools {
		p, err := exec.LookPath(tool)
		if err != nil {
			t.Skipf("no %s", tool)
		}
		if err := os.Symlink(p, filepath.Join(dir, tool)); err != nil {
			t.Fatal(err)
		}
	}
	sb := &sandbox{t: t, dir: dir, log: filepath.Join(dir, "calls.log")}
	sb.fake("id", `echo 0`)
	for name, body := range fakes {
		sb.fake(name, body)
	}
	return sb
}

func (sb *sandbox) fake(name, body string) {
	sb.t.Helper()
	text := "#!/bin/sh\necho \"" + name + " $*\" >> \"$FAKE_LOG\"\n" + body + "\n"
	if err := os.WriteFile(filepath.Join(sb.dir, name), []byte(text), 0o755); err != nil {
		sb.t.Fatal(err)
	}
}

func (sb *sandbox) run(args ...string) (*Result, string) {
	sb.t.Helper()
	bash, err := exec.LookPath("bash")
	if err != nil {
		sb.t.Skip("no bash")
	}
	file := filepath.Join(sb.dir, "linuxfw.sh")
	text := script
	if sb.full {
		text = fullScript()
	}
	if err := os.WriteFile(file, []byte(text), 0o600); err != nil {
		sb.t.Fatal(err)
	}
	_ = os.Remove(sb.log)
	_ = os.Remove(sb.log + ".loaded")
	_ = os.Remove(sb.log + ".rv")
	_ = os.MkdirAll(filepath.Join(sb.dir, "units"), 0o755)
	cmd := exec.Command(bash, append([]string{file}, args...)...)
	extra := []string{}
	if sb.rv {
		stub := filepath.Join(sb.dir, "rv.sh")
		if err := os.WriteFile(stub, []byte(rvStub), 0o600); err != nil {
			sb.t.Fatal(err)
		}
		extra = append(extra, "BASH_ENV="+stub)
	}
	cmd.Env = append(extra, "EASYRMM_FW_PATH="+sb.dir, "FAKE_LOG="+sb.log, "HOME="+sb.dir,
		"EASYRMM_FW_STATE="+filepath.Join(sb.dir, "state"), "EASYRMM_FW_NFT_FILE="+filepath.Join(sb.dir, "etc", "firewall.nft"),
		"EASYRMM_FW_UNIT_DIR="+filepath.Join(sb.dir, "units"), "EASYRMM_FW_HARDENING_FILE="+filepath.Join(sb.dir, "hardening.nft"),
		"EASYRMM_FW_SSHD_RUN="+filepath.Join(sb.dir, "sshd-run"), "EASYRMM_FW_SSHD_CONF="+filepath.Join(sb.dir, "ssh"), "EASYRMM_FW_RESOLV="+filepath.Join(sb.dir, "resolv.conf"))
	out, err := cmd.CombinedOutput()
	if err != nil {
		sb.t.Fatalf("script: %v\n%s", err, out)
	}
	r, err := ParseResult(string(out))
	if err != nil {
		sb.t.Fatalf("result: %v\n%s", err, out)
	}
	calls, _ := os.ReadFile(sb.log)
	return r, string(calls)
}

const fakeUFW = `
case "$1 $2" in
  "status ") echo "Status: active" ;;
  "status numbered")
    echo "Status: active"; echo
    echo "     To                         Action      From"
    echo "     --                         ------      ----"
    echo "[ 1] 22/tcp                     ALLOW IN    10.0.0.0/8"
    echo "[ 2] 443/tcp                    ALLOW IN    Anywhere"
    echo "[ 3] 443/tcp (v6)               ALLOW IN    Anywhere (v6)" ;;
  "status verbose") echo "Status: active"; echo "Default: deny (incoming), allow (outgoing), disabled (routed)" ;;
  "app list") echo "Available applications:"; echo "  OpenSSH"; echo "  Nginx Full" ;;
  "show added") echo "Added user rules (see 'ufw status' for running firewall):"; echo "ufw allow in 22/tcp" ;;
  "version ") echo "ufw 0.36.2" ;;
esac
exit 0`

func TestScriptNoFirewall(t *testing.T) {
	sb := newSandbox(t, nil)
	r, _ := sb.run("rules")
	if r.OK || r.Backend != "none" || !strings.Contains(r.Error, "No supported firewall") {
		t.Errorf("%+v", r)
	}
	r, _ = sb.run("status")
	if !r.OK || r.Backend != "none" || r.Rules != nil {
		t.Errorf("status %+v", r)
	}
}

func TestScriptUFWRules(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW})
	r, _ := sb.run("rules", "time-limit=120")
	if !r.OK || r.Backend != "ufw" || !r.Active || r.Rules == nil || len(*r.Rules) != 2 {
		t.Fatalf("%+v", r)
	}
	// The IPv4 and IPv6 lines of one rule are listed as one.
	rules := *r.Rules
	if rules[0].ID != "22/tcp ALLOW IN 10.0.0.0/8" || rules[1].ID != "443/tcp ALLOW IN Anywhere" {
		t.Errorf("rules %+v", rules)
	}
	if !slices.Equal(r.Profiles, []string{"OpenSSH", "Nginx Full"}) {
		t.Errorf("profiles %q", r.Profiles)
	}
	if len(r.Chains) != 1 || !strings.HasPrefix(r.Chains[0].Policy, "deny (incoming)") {
		t.Errorf("chains %+v", r.Chains)
	}
}

func TestScriptUFWChanges(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW})
	// A rule that would cut SSH off is refused, and ufw is not asked to add it.
	r, calls := sb.run("rule_add", "r-action=deny", "r-dir=in", "r-proto=tcp", "r-port=20-30")
	if r.OK || !strings.Contains(r.Error, "block SSH") || strings.Contains(calls, "ufw deny") {
		t.Errorf("ssh cut: %+v\n%s", r, calls)
	}
	// With an address it is fine, and ufw gets words, not a shell line.
	r, calls = sb.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=8080-8090", "r-addr=10.0.0.0/8", "r-comment=web ui")
	if !r.OK || r.Persistent == nil || !*r.Persistent {
		t.Errorf("add: %+v", r)
	}
	if !strings.Contains(calls, "ufw allow in from 10.0.0.0/8 to any port 8080:8090 proto tcp comment web ui") {
		t.Errorf("calls:\n%s", calls)
	}
	// A rule already there is not added again.
	_, calls = sb.run("rule_add", "r-action=allow", "r-dir=in", "r-proto=tcp", "r-port=22")
	if strings.Contains(calls, "ufw allow") {
		t.Errorf("duplicate added:\n%s", calls)
	}
	// Removal finds the rule's number by its text, not by a stale number.
	r, calls = sb.run("rule_remove", "id=443/tcp ALLOW IN Anywhere")
	// Both the IPv4 line (2) and its IPv6 twin (3) go, the higher number first.
	if !r.OK || !strings.Contains(calls, "ufw --force delete 3\nufw --force delete 2\n") {
		t.Errorf("remove: %+v\n%s", r, calls)
	}
	// The IPv6 line alone is removed by its own text, the IPv4 line stays.
	r, calls = sb.run("rule_remove", "id=443/tcp (v6) ALLOW IN Anywhere (v6)")
	if !r.OK || !strings.Contains(calls, "ufw --force delete 3\n") || strings.Contains(calls, "delete 2") {
		t.Errorf("v6 remove: %+v\n%s", r, calls)
	}
	r, calls = sb.run("rule_remove", "id=9999/tcp ALLOW IN Anywhere")
	if r.OK || strings.Contains(calls, "delete") || r.Rules == nil {
		t.Errorf("stale remove: %+v\n%s", r, calls)
	}
}

func TestScriptRefusals(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW})
	for name, args := range map[string][]string{
		"bad action":   {"rule_add", "r-action=permit", "r-proto=tcp", "r-port=80"},
		"bad port":     {"rule_add", "r-action=allow", "r-proto=tcp", "r-port=80;reboot"},
		"bad address":  {"rule_add", "r-action=allow", "r-proto=tcp", "r-port=80", "r-addr=$(reboot)"},
		"bad comment":  {"rule_add", "r-action=allow", "r-proto=tcp", "r-port=80", "r-comment=a'b"},
		"any, no addr": {"rule_add", "r-action=allow", "r-proto=any"},
		"unknown arg":  {"rules", "--help"},
		"no id":        {"rule_remove"},
	} {
		r, calls := sb.run(args...)
		if r.OK || r.Error == "" || strings.Contains(calls, "ufw allow") || strings.Contains(calls, "ufw delete") {
			t.Errorf("%s: %+v\n%s", name, r, calls)
		}
	}
}

func TestScriptUFWTemplate(t *testing.T) {
	sb := newSandbox(t, map[string]string{"ufw": fakeUFW})
	r, calls := sb.run("template_apply", "mode=check", "backend=ufw",
		"t-rule=allow|in|tcp|22|||", "t-rule=allow|in|tcp|8443|||")
	if !r.OK || r.Template == nil || r.Template.Mode != "check" || len(r.Template.Items) != 2 {
		t.Fatalf("%+v", r)
	}
	if !r.Template.Items[0].Present || r.Template.Items[1].Present {
		t.Errorf("items %+v", r.Template.Items)
	}
	if strings.Contains(calls, "ufw allow") {
		t.Errorf("a check changed the firewall:\n%s", calls)
	}
	r, calls = sb.run("template_apply", "mode=apply", "backend=ufw", "t-rule=allow|in|tcp|22|||", "t-rule=allow|in|tcp|8443|||")
	if !r.OK || !strings.Contains(calls, "ufw allow in 8443/tcp") || strings.Contains(calls, "ufw allow in 22/tcp") {
		t.Errorf("apply: %+v\n%s", r, calls)
	}
	// A template for another firewall is refused before anything changes.
	r, calls = sb.run("template_apply", "mode=apply", "backend=nftables", "t-rule=allow|in|tcp|8443|||")
	if r.OK || !strings.Contains(r.Error, "nftables") || strings.Contains(calls, "ufw allow") {
		t.Errorf("wrong backend: %+v\n%s", r, calls)
	}
}

const fakeNFT = `
case "$1 $2" in
  "list tables") echo "table inet filter"; echo "table ip nat" ;;
  "--version ") echo "nftables v1.0.9 (Old Doc Yardley)" ;;
  "-a list")
if [ "$3" = chain ]; then
cat <<'EOT'
table inet filter { # handle 1
	chain input { # handle 1
		type filter hook input priority filter; policy drop;
		ct state established,related accept # handle 4
		tcp dport { 22, 443 } accept # handle 5
		iifname "lo" accept # handle 6
	}
}
EOT
exit 0
fi
cat <<'EOT'
table inet filter { # handle 1
	chain input { # handle 1
		type filter hook input priority filter; policy drop;
		ct state established,related accept # handle 4
		tcp dport { 22, 443 } accept # handle 5
		iifname "lo" accept # handle 6
	}
	chain forward { # handle 2
		type filter hook forward priority filter; policy drop;
	}
	set blocked { # handle 3
		type ipv4_addr
		elements = { 192.0.2.1 }
	}
}
table ip nat { # handle 2
	chain postrouting { # handle 1
		type nat hook postrouting priority srcnat; policy accept;
		oifname "eth0" masquerade # handle 2
	}
}
EOT
;;
esac
exit 0`

func TestScriptNFTRules(t *testing.T) {
	// The first table line in real nft output ends in "{" with a handle
	// comment under -a; the script's parser must cope with both forms.
	sb := newSandbox(t, map[string]string{"nft": fakeNFT})
	r, _ := sb.run("rules")
	if !r.OK || r.Backend != "nftables" || r.Layer != "nftables" || !strings.Contains(r.Version, "nftables v1.0.9") {
		t.Fatalf("%+v", r)
	}
	if r.Rules == nil || len(*r.Rules) != 4 {
		t.Fatalf("rules %+v", r.Rules)
	}
	rules := *r.Rules
	if rules[1].ID != "inet filter input 5 41b984cdc3ec" || rules[1].Raw != "tcp dport { 22, 443 } accept" || rules[1].Section != "inet filter input" {
		t.Errorf("rule %+v", rules[1])
	}
	if rules[3].ID != "ip nat postrouting 2 bea7e5133ed6" {
		t.Errorf("nat rule %+v", rules[3])
	}
	var input *Chain
	for i, c := range r.Chains {
		if c.Name == "input" {
			input = &r.Chains[i]
		}
	}
	if len(r.Chains) != 3 || input == nil || input.Policy != "drop" || input.Table != "inet filter" {
		t.Errorf("chains %+v", r.Chains)
	}
}

func TestScriptNFTRemoveRefusesBadIDs(t *testing.T) {
	sb := newSandbox(t, map[string]string{"nft": fakeNFT})
	for _, id := range []string{"inet filter input", "inet filter input x", "inet fil;ter input 5", "inet filter input 5 6 7", "inet filter input 5 zz"} {
		r, calls := sb.run("rule_remove", "id="+id)
		if r.OK || strings.Contains(calls, "nft delete") {
			t.Errorf("%q: %+v\n%s", id, r, calls)
		}
	}
}

func TestScriptFirewalldRules(t *testing.T) {
	sb := newSandbox(t, map[string]string{"firewall-cmd": `
case "$*" in
  "--state") echo running ;;
  "--version") echo 1.3.4 ;;
  "--get-active-zones") echo public; echo "  interfaces: eth0" ;;
  "--zone=public --list-ports") echo "8080/tcp 9000-9100/udp" ;;
  "--zone=public --list-services") echo "ssh http" ;;
  "--zone=public --list-rich-rules") echo 'rule family="ipv4" source address="10.0.0.0/8" port port="22" protocol="tcp" accept' ;;
  "--zone=public --get-target") echo default ;;
  "--get-zones") echo "public dmz" ;;
  "--get-default-zone") echo public ;;
esac
exit 0`})
	r, _ := sb.run("rules")
	if !r.OK || r.Backend != "firewalld" || r.Rules == nil || len(*r.Rules) != 5 {
		t.Fatalf("%+v", r)
	}
	ids := []string{}
	for _, e := range *r.Rules {
		ids = append(ids, e.ID)
	}
	if !slices.Contains(ids, "public|port|8080/tcp") || !slices.Contains(ids, "public|service|ssh") ||
		!slices.Contains(ids, `public|rich|rule family="ipv4" source address="10.0.0.0/8" port port="22" protocol="tcp" accept`) {
		t.Errorf("ids %q", ids)
	}
	if len(r.Chains) != 1 || r.Chains[0].Name != "public" {
		t.Errorf("zones %+v", r.Chains)
	}
	// Outbound rules are not supported here.
	r, _ = sb.run("rule_add", "r-action=allow", "r-dir=out", "r-proto=tcp", "r-port=25")
	if r.OK || !strings.Contains(r.Error, "Outbound") {
		t.Errorf("outbound: %+v", r)
	}
	// A removal runs against the permanent and the running configuration.
	r, calls := sb.run("rule_remove", "id=public|service|http")
	if !r.OK || !strings.Contains(calls, "--permanent --zone=public --remove-service=http") || !strings.Contains(calls, "--zone=public --remove-service=http") {
		t.Errorf("remove: %+v\n%s", r, calls)
	}
}

func TestScriptIsBash(t *testing.T) {
	if !strings.HasPrefix(script, "#!/bin/bash\n") {
		t.Error("the script's interpreter")
	}
	for _, banned := range []string{"| sh", "| bash", "eval $"} {
		if strings.Contains(script, banned) {
			t.Errorf("the script contains %q", banned)
		}
	}
}

// fakeNFTExtras is an nftables whose own table holds rules EasyRMM tagged: two that may go, and four that must
// stay (loopback, established connections, SSH, and an address with an SSH session open), plus one nobody tagged.
const fakeNFTExtras = `
# the old shared table is gone on this computer
case "$*" in *" inet easyrmm") exit 1 ;; esac
case "$1 $2" in
  "list tables") echo "table inet easyrmm_fw" ;;
  "--version ") echo "nftables v1.0.9" ;;
  "list table")
cat <<'EOT'
table inet easyrmm_fw {
	chain input {
		type filter hook input priority -10; policy accept;
		tcp dport 8443 accept comment "easyrmm:0123456789ab old"
		tcp dport 9000 accept comment "easyrmm:aaaaaaaaaaaa old"
		iifname "lo" accept comment "easyrmm:bbbbbbbbbbbb lo"
		ct state established,related accept comment "easyrmm:cccccccccccc est"
		tcp dport 22 accept comment "easyrmm:dddddddddddd ssh"
		ip saddr 192.0.2.7 accept comment "easyrmm:eeeeeeeeeeee admin"
		tcp dport 9999 accept comment "by hand"
	}
}
EOT
;;
  "-a list")
cat <<'EOT'
table inet easyrmm_fw { # handle 7
	chain input { # handle 1
		type filter hook input priority -10; policy accept;
		tcp dport 8443 accept comment "easyrmm:0123456789ab old" # handle 11
		tcp dport 9000 accept comment "easyrmm:aaaaaaaaaaaa old" # handle 12
		iifname "lo" accept comment "easyrmm:bbbbbbbbbbbb lo" # handle 13
		ct state established,related accept comment "easyrmm:cccccccccccc est" # handle 14
		tcp dport 22 accept comment "easyrmm:dddddddddddd ssh" # handle 15
		ip saddr 192.0.2.7 accept comment "easyrmm:eeeeeeeeeeee admin" # handle 16
		tcp dport 9999 accept comment "by hand" # handle 17
	}
}
EOT
;;
esac
exit 0`

const fakeSS = `echo "ESTAB 0 0 10.0.0.5:22 192.0.2.7:51234"; exit 0`

var allKeys = []string{"x-key=0123456789ab", "x-key=aaaaaaaaaaaa", "x-key=bbbbbbbbbbbb", "x-key=cccccccccccc", "x-key=dddddddddddd", "x-key=eeeeeeeeeeee"}

func extrasSandbox(t *testing.T) *sandbox {
	sb := newSandbox(t, map[string]string{"nft": fakeNFTExtras, "ss": fakeSS, "nft-restore-marker": "exit 0"})
	sb.rv = true
	return sb
}

const testOp = "0a1b2c3d-0000-4000-8000-000000000001"

func pruneArgs(op string, window string, keys ...string) []string {
	return append(append([]string{"template_apply", "mode=prune", "backend=nftables", "op=" + op, "window=" + window}, keys...), "time-limit=60")
}

func rvCalls(sb *sandbox) string {
	b, _ := os.ReadFile(sb.log + ".rv")
	return string(b)
}

func kept(r *Result) map[string]string {
	out := map[string]string{}
	for _, e := range r.Template.ExtraRules {
		out[e.Key] = e.Kept
	}
	return out
}

// Guard 1: a preview lists exactly what would go and what must stay, and changes nothing.
func TestScriptPreviewListsAndChangesNothing(t *testing.T) {
	sb := extrasSandbox(t)
	r, calls := sb.run("template_apply", "mode=preview", "backend=nftables")
	if !r.OK || r.Template == nil || r.Template.Mode != "preview" || len(r.Template.ExtraRules) != 6 || len(r.Template.Extras) != 6 {
		t.Fatalf("%+v\n%s", r, calls)
	}
	if strings.Contains(calls, "nft delete") || strings.Contains(calls, "nft -f") || strings.Contains(calls, "nft add") {
		t.Errorf("a preview changed the firewall:\n%s", calls)
	}
	k := kept(r)
	for key, want := range map[string]string{
		"0123456789ab": "", "aaaaaaaaaaaa": "",
		"bbbbbbbbbbbb": "loopback", "cccccccccccc": "established", "dddddddddddd": "SSH (port 22)", "eeeeeeeeeeee": "current SSH session (192.0.2.7)",
	} {
		if (want == "") != (k[key] == "") || !strings.Contains(k[key], want) {
			t.Errorf("%s: kept = %q, want it to mention %q", key, k[key], want)
		}
	}
	for _, e := range r.Template.ExtraRules {
		if e.Raw == "" || strings.Contains(e.Raw, "# handle") {
			t.Errorf("rule text %q", e.Raw)
		}
	}
}

// Guard 2: a removal never takes loopback, established connections, SSH or an SSH session's address, even when
// asked, and never an untagged rule.
func TestScriptPruneNeverRemovesWhatKeepsAComputerReachable(t *testing.T) {
	sb := extrasSandbox(t)
	r, calls := sb.run(pruneArgs(testOp, "30", allKeys...)...)
	if !r.OK || !strings.Contains(r.Message, "2 extra rules removed") {
		t.Fatalf("%+v\n%s", r, calls)
	}
	for _, h := range []string{"11", "12"} {
		if !strings.Contains(calls, "nft delete rule inet easyrmm_fw input handle "+h) {
			t.Errorf("handle %s was not removed:\n%s", h, calls)
		}
	}
	for _, h := range []string{"13", "14", "15", "16", "17"} {
		if strings.Contains(calls, "handle "+h+"\n") || strings.HasSuffix(strings.TrimSpace(calls), "handle "+h) {
			t.Errorf("a rule that must stay (handle %s) was removed:\n%s", h, calls)
		}
	}
	if r.Template.RevertSeconds != 30 {
		t.Errorf("revert seconds %d", r.Template.RevertSeconds)
	}
	if r.Change == nil || r.Change.State != "armed" || r.Change.OpID != testOp {
		t.Errorf("the result does not report the armed change: %+v", r.Change)
	}
	// A key that is not listed as an extra (the template's own rule, or invented) is not touched; the change that
	// was armed for it is put back at once, so nothing stays armed.
	_, calls = sb.run(pruneArgs(testOp, "30", "x-key=ffffffffffff", "x-key=notakey")...)
	if strings.Contains(calls, "nft delete") {
		t.Errorf("an unlisted key removed something:\n%s", calls)
	}
	if rv := rvCalls(sb); !strings.Contains(rv, "rv_revert_now "+testOp) {
		t.Errorf("a removal that removed nothing left its change armed:\n%s", rv)
	}
}

// Guard 3: the change is armed before the first rule goes, with the kind that puts them back, and it persists
// nothing until it is kept; keeping makes the rules permanent.
func TestScriptPruneIsArmedFirstAndKeptByKeep(t *testing.T) {
	sb := extrasSandbox(t)
	if _, calls := sb.run(pruneArgs(testOp, "90", "x-key=0123456789ab")...); !strings.Contains(calls, "nft delete rule") {
		t.Fatalf("nothing was removed:\n%s", calls)
	}
	rv := rvCalls(sb)
	if !strings.HasPrefix(rv, "rv_arm "+testOp+" linux_firewall_prune 90 fw-prune") {
		t.Fatalf("the change was not armed first as a prune:\n%s", rv)
	}
	if _, err := os.Stat(filepath.Join(sb.dir, "etc", "firewall.nft")); err == nil {
		t.Errorf("the rules were made permanent before they were kept")
	}
	r, _ := sb.run("change_keep", "op="+testOp)
	if !r.OK || r.Change == nil || r.Change.State != "kept" {
		t.Fatalf("keep: %+v", r)
	}
	if _, err := os.Stat(filepath.Join(sb.dir, "etc", "firewall.nft")); err != nil {
		t.Errorf("keeping did not make the rules permanent: %v", err)
	}
}

// A removal that cannot be undone is not started: no library, no operation ID, no keys, a bad window.
func TestScriptPruneRefusesWithoutARevert(t *testing.T) {
	sb := extrasSandbox(t)
	sb.rv = false
	r, calls := sb.run(pruneArgs(testOp, "30", "x-key=0123456789ab")...)
	if r.OK || r.Code != "revert_unavailable" || strings.Contains(calls, "nft delete") {
		t.Errorf("no library: %+v\n%s", r, calls)
	}
	sb = extrasSandbox(t)
	for name, args := range map[string][]string{
		"no keys":  pruneArgs(testOp, "30"),
		"no op":    {"template_apply", "mode=prune", "backend=nftables", "window=30", "x-key=0123456789ab"},
		"no time":  pruneArgs(testOp, "0", "x-key=0123456789ab"),
		"too long": pruneArgs(testOp, "9999", "x-key=0123456789ab"),
	} {
		r, calls := sb.run(args...)
		if r.OK || r.Error == "" || strings.Contains(calls, "nft delete") {
			t.Errorf("%s: %+v\n%s", name, r, calls)
		}
	}
	// Another change is open: nothing is removed.
	sb = extrasSandbox(t)
	if err := os.WriteFile(sb.log+".busy", []byte("ffffffff-0000\n"), 0o600); err != nil {
		t.Fatal(err)
	}
	r, calls = sb.run(pruneArgs(testOp, "30", "x-key=0123456789ab")...)
	if r.OK || r.Code != "revert_pending" || strings.Contains(calls, "nft delete") {
		t.Errorf("a change is open: %+v\n%s", r, calls)
	}
}

func TestParamsForAPruneNeedKeysAndAToken(t *testing.T) {
	check := func(p Params) map[string]string {
		f := apperr.Fields{}
		p.Check(f)
		return fieldsOf(t, f)
	}
	base := Params{Action: ActionTemplateApply, Mode: ModePrune, Keys: []string{"0123456789ab"}, RevertToken: "0a1b2c3d-0000"}
	if got := check(base); got != nil {
		t.Errorf("a valid removal: %v", got)
	}
	noKeys, badKey, noToken := base, base, base
	noKeys.Keys, badKey.Keys, noToken.RevertToken = nil, []string{"x; reboot"}, ""
	for name, p := range map[string]Params{"keys": noKeys, "bad key": badKey, "token": noToken} {
		if len(check(p)) == 0 {
			t.Errorf("%s was accepted", name)
		}
	}
	base.OpID, base.Window = uuid.MustParse("0a1b2c3d-0000-4000-8000-000000000001"), RevertSeconds
	if got := base.Args(60); !slices.Contains(got, "x-key=0123456789ab") || !slices.Contains(got, "window=90") || !slices.Contains(got, "op=0a1b2c3d-0000-4000-8000-000000000001") {
		t.Errorf("args %q", got)
	}
}
