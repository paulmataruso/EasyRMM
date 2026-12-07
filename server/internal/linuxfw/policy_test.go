package linuxfw

import (
	"os/exec"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
)

func TestFullScriptHasThePolicyAndParses(t *testing.T) {
	full := fullScript()
	if strings.Contains(full, policyMarker) {
		t.Fatal("the marker is still in the script")
	}
	for _, fn := range []string{"policy_main()", "policy_arg()", "pol_lines()", "pol_persist()"} {
		if !strings.Contains(full, fn) {
			t.Errorf("the script has no %s", fn)
		}
	}
	bash, err := exec.LookPath("bash")
	if err != nil {
		t.Skip("needs bash")
	}
	cmd := exec.Command(bash, "-n")
	cmd.Stdin = strings.NewReader(full)
	if out, err := cmd.CombinedOutput(); err != nil {
		t.Fatalf("the script does not parse: %v\n%s", err, out)
	}
}

// The policy actions are reached through fwpolicy (preview first) and the changes (keep, revert), never through
// the generic Start.
func TestPolicyActionsAreNotStartable(t *testing.T) {
	for _, a := range policyActions {
		if slices.Contains(actions, a) {
			t.Errorf("%s is in the actions Start accepts", a)
		}
		p := Params{Action: a, OpID: uuid.New()}
		f := apperr.Fields{}
		p.Check(f)
		if fieldsOf(t, f)["action"] == "" {
			t.Errorf("Start's check accepts %s", a)
		}
	}
}

func TestParseResultTakesAPolicyResult(t *testing.T) {
	line := ResultPrefix + `{"action":"policy_preview","ok":true,"error":"","message":"","backend":"nftables","layer":"nftables","active":true,` +
		`"version":"","available":["nftables"],"persistent":null,"note":"","policy":{"refusals":[]},"change":null}`
	r, err := ParseResult(line)
	if err != nil || string(r.Policy) != `{"refusals":[]}` {
		t.Fatalf("%v %+v", err, r)
	}
}

func TestSpecWordsUseTheHostsPortsAndEveryChoice(t *testing.T) {
	op := uuid.New()
	req := fwpolicy.Request{Spec: fwpolicy.Spec{
		OpID: op, RevertMinutes: 7, ICMPEcho: fwpolicy.EchoManagement, VirtualNetworks: false,
		Management:   []string{"10.20.0.0/24"},
		ExtraPorts:   []fwpolicy.ExtraPort{{Protocol: "tcp", Port: "8443", From: "custom", Addresses: []string{"192.0.2.7"}}},
		Keep:         []fwpolicy.Keep{{Ref: "inet filter input 4 abc", Disable: true}, {Ref: "inet filter input 5 def"}},
		Acknowledged: []string{"x"},
	}, Resolved: []fwpolicy.Resolved{
		{ID: "ssh", From: "management", Rules: []fwcatalog.Rule{{Protocol: "tcp", Port: "22"}, {Protocol: "tcp", Port: "2222"}}},
		{ID: "ping", From: "any", Rules: []fwcatalog.Rule{{Protocol: "icmp", ICMPType: "echo-request"}}},
	}}
	req.Ports = fwpolicy.HostPorts{SSH: []string{"22", "2222"}}
	got := specWords(req)
	for _, want := range []string{
		"p-sshport=22", "p-sshport=2222", "p-op=" + op.String(), "p-window=420", "p-echo=management", "p-vnet=0", "p-mgmt=10.20.0.0/24",
		"p-allow=tcp|22|management|", "p-allow=tcp|2222|management|", "p-allow=tcp|8443|custom|192.0.2.7",
		"p-drop=inet filter input 4 abc", "p-ack=x",
	} {
		if !slices.Contains(got, want) {
			t.Errorf("no %q in %q", want, got)
		}
	}
	if slices.Contains(got, "p-drop=inet filter input 5 def") {
		t.Error("a rule that is kept was sent as disabled")
	}
	for _, w := range got {
		if strings.Contains(w, "icmp") {
			t.Errorf("an ICMP rule became an allow word: %q", w)
		}
	}
}
