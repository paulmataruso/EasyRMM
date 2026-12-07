package policy

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"os/exec"
	"regexp"
	"slices"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/changes"
	"github.com/paulmataruso/easyrmm/server/internal/fwcatalog"
	"github.com/paulmataruso/easyrmm/server/internal/fwpolicy"
	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/firewall"
)

func sum(s string) string {
	h := sha256.Sum256([]byte(s))
	return hex.EncodeToString(h[:])
}

// The generated scripts and the runner are what src/ builds (the firewall's gen.sh).
func TestGenCheck(t *testing.T) {
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3")
	}
	out, err := exec.Command("bash", "../gen.sh", "--check").CombinedOutput() //nolint:gosec // G204: the module's own script
	if err != nil {
		t.Fatalf("gen.sh --check: %v\n%s", err, out)
	}
}

func TestPinsMatchScripts(t *testing.T) {
	for _, n := range []string{"policy_ports", "policy_preview", "policy_apply", "policy_undo"} {
		if got := sum(script(n)); got != pins[n] {
			t.Errorf("%s: SHA-256 %s, pinned %s", n, got, pins[n])
		}
	}
	if got := sum(Runner); got != pins["firewall-revert"] {
		t.Errorf("the runner: SHA-256 %s, pinned %s", got, pins["firewall-revert"])
	}
}

// The scripts that arm the way back carry the runner and its hash; the task checks the file against that hash.
func TestRunnerIsInsideTheArmingScripts(t *testing.T) {
	b64 := base64.StdEncoding.EncodeToString([]byte(Runner))
	for _, n := range []string{"policy_apply", "policy_undo"} {
		s := script(n)
		if !strings.Contains(s, b64) || !strings.Contains(s, "$FwRunSha = '"+pins["firewall-revert"]+"'") {
			t.Errorf("%s does not carry the runner and its hash", n)
		}
	}
	for _, n := range []string{"policy_preview", "policy_ports"} {
		if strings.Contains(script(n), "$FwRunText") {
			t.Errorf("%s carries the runner and never arms anything", n)
		}
	}
}

func TestCatalog(t *testing.T) {
	c, err := winmod.NewCatalog(Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	a, ok := c.Lookup(PortsAction)
	if !ok {
		t.Fatal("no policy_ports")
	}
	if !a.IsPlainRead() || a.Freshness == 0 || a.Changes || a.NeedsConfirm() {
		t.Errorf("policy_ports is not a snapshot read: %+v", a)
	}
	if res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"rdp":["3389"],"winrm":["5985"],"ssh":[]},"error":null}`); err != nil || !res.OK {
		t.Errorf("a ports result is refused: %v", err)
	}
}

// The order that keeps a computer reachable: the way back is armed before anything changes, the allow rules come first and the profiles
// (the block) last, and nothing the wizard does touches outbound traffic or deletes a rule it did not add.
func TestApplyOrder(t *testing.T) {
	apply := script("policy_apply")
	at := func(s, sub string) int {
		i := strings.Index(s, sub)
		if i < 0 {
			t.Fatalf("%q is not in the script", sub)
		}
		return i
	}
	body := apply[at(apply, "try {\n    $id = [guid]::Parse"):]
	if at(body, "Install-ChangeRevert") > at(body, "Invoke-PolicyChange") {
		t.Error("the way back is armed after the change")
	}
	if at(body, "Get-PolicyAnalysis") > at(body, "Install-ChangeRevert") {
		t.Error("the refusals are judged after the way back is armed")
	}
	fn := apply[at(apply, "function Invoke-PolicyChange"):]
	fn = fn[:at(fn, "\n}\n")]
	if at(fn, "New-PolicyRule") >= at(fn, "Set-PolicyRuleEnabled") || at(fn, "Set-PolicyRuleEnabled") >= at(fn, "Set-PolicyProfile") {
		t.Error("the change is not allow rules, then turned-off rules, then the profiles")
	}
	if strings.Contains(fn, "DefaultOutbound") || strings.Contains(apply, "-DefaultOutboundAction") {
		t.Error("the wizard touches the outbound default")
	}
	// the only rule removal is by a name the wizard wrote
	for _, m := range regexp.MustCompile(`(?m)^.*Remove-NetFirewallRule.*$`).FindAllString(apply, -1) {
		if !strings.Contains(m, "function") && !strings.Contains(m, "-Name $fn_Name") {
			t.Errorf("a rule is removed without its name: %s", strings.TrimSpace(m))
		}
	}
}

// Scripts never write outside the firewall (no files, no registry writes, no service changes) except through hostrun.
func TestScriptsStayInTheFirewall(t *testing.T) {
	for _, n := range []string{"policy_apply", "policy_undo", "policy_preview"} {
		s := script(n)
		for _, bad := range []string{"Set-Service", "Stop-Service", "Restart-Service", "Invoke-Expression", "Set-ItemProperty", "Remove-Item -Path", "netsh", "$env:"} {
			// hostrun's library writes its own folder and key
			if strings.Contains(s, bad) && bad != "Set-ItemProperty" && bad != "Remove-Item -Path" {
				t.Errorf("%s uses %s", n, bad)
			}
		}
	}
}

func resolved(t *testing.T, sp fwpolicy.Spec, ports fwpolicy.HostPorts) fwpolicy.Request {
	t.Helper()
	sp.OpID = uuid.MustParse("0a1b2c3d-1111-2222-3333-444455556666")
	spec, err := fwpolicy.Normalize(sp, fwcatalog.Windows)
	if err != nil {
		t.Fatal(err)
	}
	rs, err := fwpolicy.Resolve(spec, fwcatalog.Windows, ports)
	if err != nil {
		t.Fatal(err)
	}
	return fwpolicy.Request{Spec: spec, Resolved: rs, SpecSha: fwpolicy.SpecSha(spec, rs)}
}

func build(t *testing.T, r fwpolicy.Request) request {
	t.Helper()
	raw, err := BuildRequest(r)
	if err != nil {
		t.Fatal(err)
	}
	var req request
	if err := json.Unmarshal(raw, &req); err != nil {
		t.Fatal(err)
	}
	return req
}

func TestBuildRequestRDPAndManagement(t *testing.T) {
	r := resolved(t, fwpolicy.Spec{
		Services:   []fwpolicy.Allow{{ID: "rdp", From: fwpolicy.FromManagement}},
		Management: []string{"10.20.0.0/24", "192.0.2.7"},
		ICMPEcho:   fwpolicy.EchoBlock,
	}, fwpolicy.HostPorts{RDP: []string{"3390"}})
	req := build(t, r)
	if req.Prefix != "EasyRMM-P-0a1b2c3d-" {
		t.Errorf("prefix %q", req.Prefix)
	}
	if len(req.Rules) != 3 {
		t.Fatalf("%d rules, want the management rule and RDP's TCP and UDP: %+v", len(req.Rules), req.Rules)
	}
	m := req.Rules[0]
	if m.Name != "EasyRMM-P-0a1b2c3d-01" || m.Protocol != "Any" || m.LocalPort != "" || !slices.Equal(m.Remote, []string{"10.20.0.0/24", "192.0.2.7"}) {
		t.Errorf("the management rule is %+v", m)
	}
	for i, proto := range []string{"TCP", "UDP"} {
		x := req.Rules[i+1]
		if x.Protocol != proto || x.LocalPort != "3390" || !slices.Equal(x.Remote, []string{"10.20.0.0/24", "192.0.2.7"}) {
			t.Errorf("RDP's %s rule is %+v (the computer's own port, not 3389)", proto, x)
		}
	}
	if !slices.Equal(req.HostRdp, []string{"3390"}) {
		t.Errorf("hostRdp %v", req.HostRdp)
	}
	if req.WindowSeconds != 600 || req.Echo != "block" {
		t.Errorf("window %d echo %s", req.WindowSeconds, req.Echo)
	}
	for _, x := range req.Rules {
		if !regexp.MustCompile(`^EasyRMM-P-[0-9a-f]{8}-[0-9A-Za-z]{2}$`).MatchString(x.Name) || x.Remote == nil {
			t.Errorf("rule %+v", x)
		}
	}
}

func TestBuildRequestScopesAndPing(t *testing.T) {
	r := resolved(t, fwpolicy.Spec{
		Services:   []fwpolicy.Allow{{ID: "https", From: fwpolicy.FromLocal}, {ID: "winrm-http", From: fwpolicy.FromCustom, Addresses: []string{"198.51.100.0/24"}}},
		ExtraPorts: []fwpolicy.ExtraPort{{Protocol: "tcp", Port: "8443", From: fwpolicy.FromAny}},
		ICMPEcho:   fwpolicy.EchoAny,
	}, fwpolicy.HostPorts{})
	req := build(t, r)
	got := map[string]ruleDef{}
	for _, x := range req.Rules {
		got[x.Protocol+"/"+x.LocalPort+x.ICMPType] = x
	}
	if x := got["TCP/443"]; !slices.Equal(x.Remote, []string{"LocalSubnet"}) {
		t.Errorf("https from local: %+v", x)
	}
	if x := got["TCP/5985"]; !slices.Equal(x.Remote, []string{"198.51.100.0/24"}) {
		t.Errorf("winrm from a typed network: %+v", x)
	}
	if x, ok := got["TCP/8443"]; !ok || len(x.Remote) != 0 {
		t.Errorf("an extra port from anywhere: %+v", x)
	}
	if _, ok := got["ICMPv4/8"]; !ok {
		t.Errorf("no ping rule: %v", got)
	}
	if _, ok := got["ICMPv6/128"]; !ok {
		t.Errorf("no ICMPv6 ping rule: %v", got)
	}
	// a request with no rule has no management rule
	for _, x := range req.Rules {
		if x.Protocol == "Any" {
			t.Errorf("a rule for every protocol without a management network: %+v", x)
		}
	}
}

func TestBuildRequestDedupesAndCaps(t *testing.T) {
	r := resolved(t, fwpolicy.Spec{
		Services: []fwpolicy.Allow{{ID: "ping", From: fwpolicy.FromAny}},
		ICMPEcho: fwpolicy.EchoAny,
	}, fwpolicy.HostPorts{})
	req := build(t, r)
	n := 0
	for _, x := range req.Rules {
		if x.Protocol == "ICMPv4" {
			n++
		}
	}
	if n != 1 {
		t.Errorf("%d ICMPv4 ping rules, want 1 (the service and the ping setting say the same)", n)
	}
	// too many rules
	var extra []fwpolicy.ExtraPort
	for i := 1; i <= 100; i++ {
		extra = append(extra, fwpolicy.ExtraPort{Protocol: "tcp", Port: itoa(20000 + i), From: fwpolicy.FromAny})
	}
	big := resolved(t, fwpolicy.Spec{ExtraPorts: extra, ICMPEcho: fwpolicy.EchoBlock}, fwpolicy.HostPorts{})
	if _, err := BuildRequest(big); err == nil {
		t.Error("100 rules were accepted")
	}
}

func itoa(n int) string {
	var b []byte
	for ; n > 0; n /= 10 {
		b = append([]byte{byte('0' + n%10)}, b...)
	}
	return string(b)
}

func TestParse(t *testing.T) {
	ok, err := parse("noise\n" + winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"change":{"state":"armed"}},"error":null}` + "\n")
	if err != nil || !ok.OK {
		t.Fatalf("%v %+v", err, ok)
	}
	no, err := parse(winmod.ResultPrefix + `{"ok":false,"version":1,"data":null,"error":{"code":"no_way_in","message":"x"}}`)
	if err != nil || no.OK || no.Err.Code != "no_way_in" {
		t.Fatalf("%v %+v", err, no)
	}
	for _, bad := range []string{"", "nothing here", winmod.ResultPrefix + `{"ok":false,"data":null,"error":null}`, winmod.ResultPrefix + "{"} {
		if _, err := parse(bad); err == nil {
			t.Errorf("%q was read", bad)
		}
	}
}

func TestWithServerAddsAddresses(t *testing.T) {
	out := withServer(json.RawMessage(`{"changes":[],"refusals":[]}`))
	var m map[string]json.RawMessage
	if err := json.Unmarshal(out, &m); err != nil {
		t.Fatal(err)
	}
	if _, ok := m["serverAddresses"]; !ok || string(m["changes"]) != "[]" {
		t.Errorf("%s", out)
	}
	if string(withServer(json.RawMessage(`[1]`))) != `[1]` {
		t.Error("a preview that is no object was changed")
	}
}

// A policy change is kept, put back and read by the firewall package's change_control jobs: the wizard has no keep or revert script of its own.
func TestPolicyChangesUseTheOneKeepRevertPath(t *testing.T) {
	id := uuid.New()
	for _, name := range []string{ModulePolicy, ModulePolicyUndo} {
		m := firewall.ChangeModuleFor(name, rbac.PermDeviceHarden)
		for verb, build := range map[string]func(changes.Change) jobs.NativeJob{"keep": m.Keep, "revert": m.Revert, "status": m.Status} {
			j := build(changes.Change{ID: id, Module: name})
			if j.Kind != firewall.KindChange || j.Platform != "windows" || j.Shell != "powershell" || j.Perm != rbac.PermDeviceHarden {
				t.Errorf("%s %s: %+v", name, verb, j)
			}
			if !strings.Contains(j.Body, `"verb":"`+verb+`"`) || !strings.Contains(j.Body, id.String()) {
				t.Errorf("%s %s: the job does not carry its verb and change: %.200s", name, verb, j.Body)
			}
		}
	}
	for _, n := range []string{"change_keep", "change_revert", "policy_status"} {
		if _, err := scripts.ReadFile("scripts/" + n + ".ps1"); err == nil {
			t.Errorf("the wizard has its own %s again: use change_control", n)
		}
	}
}
