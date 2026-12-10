package install

import (
	"encoding/json"
	"reflect"
	"slices"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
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
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a
}

// The five actions are the contract's Windows ones, with the plan's permissions and tiers.
func TestCatalogue(t *testing.T) {
	want := map[string]struct {
		perm        rbac.Permission
		destructive bool
		operation   bool
	}{
		hvaccess.ActionVMAgentProbe:          {rbac.PermHyperVManage, false, false},
		hvaccess.ActionVMAgentPreflight:      {rbac.PermHyperVManage, false, false},
		hvaccess.ActionVMAgentInstallStart:   {rbac.PermHyperVManage, true, true},
		hvaccess.ActionVMAgentInstallStatus:  {rbac.PermHyperVView, false, false},
		hvaccess.ActionVMAgentInstallCleanup: {rbac.PermHyperVManage, true, false},
	}
	c := catalog(t)
	if len(c.Actions()) != len(want)+len(linuxWant) {
		t.Fatalf("%d actions", len(c.Actions()))
	}
	for name, w := range want {
		a := action(t, name)
		if a.Permission != w.perm || a.Destructive != w.destructive || (a.Operation == OperationKind) != w.operation || a.IsNative() {
			t.Errorf("%s: %+v", name, a)
		}
		if w.destructive && (!a.NeedsStepUp() || !a.NeedsConfirm() || a.Subject != "vmName") {
			t.Errorf("%s needs a step-up and the VM's name typed", name)
		}
		if a.Sensitive {
			t.Errorf("%s: a result with no secret is not sensitive", name)
		}
	}
	if !action(t, hvaccess.ActionVMAgentInstallStart).NoHold {
		t.Error("an install changes the guest only: it holds no restart")
	}
	// The Linux actions are native: the agent's own code, with no script, and the contract's native list.
	for name, w := range linuxWant {
		a := action(t, name)
		if !a.IsNative() || a.Native != a.Name || a.Script != "" || a.Permission != rbac.PermHyperVManage || a.Destructive != w {
			t.Errorf("%s: %+v", name, a)
		}
		if w && (!a.NeedsStepUp() || !a.NeedsConfirm() || a.Subject != "vmName" || !a.Changes) {
			t.Errorf("%s changes the guest: the VM's name typed and a step-up", name)
		}
		if !slices.Contains(hvaccess.NativeActions, name) {
			t.Errorf("%s is not in the contract's native list", name)
		}
	}
}

// linuxWant is the four native Linux actions, and whether each changes the guest.
var linuxWant = map[string]bool{
	hvaccess.ActionVMAgentSSHProbe:        false,
	hvaccess.ActionVMAgentSSHPreflight:    false,
	hvaccess.ActionVMAgentInstallSSHStart: true,
	hvaccess.ActionVMAgentSSHCleanup:      true,
}

// A password, a key and the token are Secret parameters: sealed apart, never audited. Nothing else is.
func TestSecretsAreSecret(t *testing.T) {
	secrets := map[string]bool{"guestPassword": true, "token": true, "sshPrivateKey": true, "sshKeyPassphrase": true, "sudoPassword": true}
	for _, a := range catalog(t).Actions() {
		for _, p := range a.Params {
			if p.Secret != secrets[p.Name] {
				t.Errorf("%s.%s: Secret = %v", a.Name, p.Name, p.Secret)
			}
			if secrets[p.Name] && p.Type != winmod.Text {
				t.Errorf("%s.%s is not text", a.Name, p.Name)
			}
		}
	}
	// A hostile value is refused or kept out of the audit: the validated audit copy holds no secret.
	a := action(t, hvaccess.ActionVMAgentInstallStart)
	in := map[string]any{
		"vmId": "aabbccdd-0000-0000-0000-000000000001", "vmName": "vm", "installId": "aabbccdd-1111-2222-3333-444455556666",
		"serverUrl": "https://rmm.example.test", "keyPin": strings.Repeat("a", 64), "guestUser": ".\\hvtest",
		"guestPassword": "SECRET-PASSWORD-VALUE", "token": "ert_SECRET-TOKEN-VALUE-0123", "opId": "11111111-2222-3333-4444-555555555555",
	}
	raw, _ := json.Marshal(in)
	chk, err := a.Validate(raw)
	if err != nil {
		t.Fatal(err)
	}
	audit, _ := json.Marshal(chk.Audit)
	if strings.Contains(string(audit), "SECRET") {
		t.Fatalf("a secret is in the audit copy: %s", audit)
	}
	if len(chk.Secrets) != 2 {
		t.Fatalf("secrets: %v", chk.Secrets)
	}
	if strings.Contains(string(chk.Params), "SECRET") {
		t.Fatalf("a secret is in the stored parameters: %s", chk.Params)
	}
}

// What the server sends is checked before a job exists: the address is https only, the pin is hex, the install ID is a GUID.
func TestParametersAreChecked(t *testing.T) {
	a := action(t, hvaccess.ActionVMAgentInstallStart)
	ok := map[string]any{
		"vmId": "aabbccdd-0000-0000-0000-000000000001", "vmName": "vm", "installId": "aabbccdd-1111-2222-3333-444455556666",
		"serverUrl": "https://rmm.example.test:8443", "keyPin": strings.Repeat("A", 64), "guestUser": "u", "guestPassword": "p",
		"token": "ert_0123456789abcdef", "opId": "11111111-2222-3333-4444-555555555555",
	}
	try := func(k string, v any) error {
		in := map[string]any{}
		for kk, vv := range ok {
			in[kk] = vv
		}
		if v == nil {
			delete(in, k)
		} else {
			in[k] = v
		}
		raw, _ := json.Marshal(in)
		_, err := a.Validate(raw)
		return err
	}
	if err := try("vmName", "vm"); err != nil {
		t.Fatalf("a good request: %v", err)
	}
	for k, v := range map[string]any{
		"serverUrl": "http://rmm.example.test", "installId": "not-a-guid", "keyPin": "xyz", "opId": nil, "token": nil, "guestPassword": nil,
	} {
		if try(k, v) == nil {
			t.Errorf("%s = %v was accepted", k, v)
		}
	}
	for _, bad := range []string{"https://x/a b", "https://x/$(id)", "https://x'; Remove-Item", "https://x\"", "https://x/path"} {
		if try("serverUrl", bad) == nil {
			t.Errorf("serverUrl %q was accepted", bad)
		}
	}
}

func TestPinsMatchScripts(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != 5 || len(pins) != 5 {
		t.Fatalf("%d scripts, %d pins", len(entries), len(pins))
	}
	for _, a := range catalog(t).Actions() {
		if a.IsNative() {
			continue
		}
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", a.Name)
		}
	}
}

// The typed results are the contract's, plus the fields only this package's scripts add; no contract field is missing.
func TestResultsHoldTheContract(t *testing.T) {
	pairs := map[string][2]any{
		"probe":     {hvaccess.VMAgentProbeResult{}, ProbeResult{}},
		"preflight": {hvaccess.VMAgentPreflightResult{}, PreflightResult{}},
		"status":    {hvaccess.VMAgentInstallStatusResult{}, StatusResult{}},
		"cleanup":   {hvaccess.VMAgentInstallCleanupResult{}, CleanupResult{}},
	}
	for name, p := range pairs {
		have := map[string]bool{}
		rt := reflect.TypeOf(p[1])
		for i := 0; i < rt.NumField(); i++ {
			have[strings.Split(rt.Field(i).Tag.Get("json"), ",")[0]] = true
		}
		ct := reflect.TypeOf(p[0])
		for i := 0; i < ct.NumField(); i++ {
			if tag := strings.Split(ct.Field(i).Tag.Get("json"), ",")[0]; !have[tag] {
				t.Errorf("%s: the contract's %q is missing", name, tag)
			}
		}
	}
	start := map[string]bool{}
	rt := reflect.TypeOf(StartResult{})
	for i := 0; i < rt.NumField(); i++ {
		start[strings.Split(rt.Field(i).Tag.Get("json"), ",")[0]] = true
	}
	for _, k := range []string{"opId", "installId", "state", "revision", "epoch", "alreadyStarted"} {
		if !start[k] {
			t.Errorf("a start result lacks %q (contract section 7.1)", k)
		}
	}
}

// What a guest wrote cannot become a result the server trusts: the typed decode refuses a field the type does not have.
func TestResultsRefuseStrangers(t *testing.T) {
	a := action(t, hvaccess.ActionVMAgentInstallStatus)
	if _, err := a.Decode(json.RawMessage(`{"known":true,"step":"start","vmState":"running"}`)); err != nil {
		t.Fatal(err)
	}
	if _, err := a.Decode(json.RawMessage(`{"known":true,"vmState":"running","password":"x"}`)); err == nil {
		t.Fatal("an unknown field was accepted")
	}
}

// The Linux install's parameters are checked before a job exists: a literal address with no name or port, the host key fingerprint, an
// https server and curl's pin. A password, a key, a passphrase, the sudo password and the token are sealed apart and never audited.
func TestLinuxParametersAreChecked(t *testing.T) {
	a := action(t, hvaccess.ActionVMAgentInstallSSHStart)
	key := "SHA256:" + strings.Repeat("A", 43)
	ok := map[string]any{
		"vmId": "aabbccdd-0000-0000-0000-000000000001", "vmName": "vm", "installId": "aabbccdd-1111-2222-3333-444455556666",
		"serverUrl": "https://rmm.example.test:8443", "curlPin": "sha256//" + strings.Repeat("B", 43) + "=", "sshAddress": "10.77.0.12", "sshPort": 22,
		"sshHostKey": key, "guestUser": "hvtest", "guestPassword": "SECRET-PW", "sshPrivateKey": "SECRET-KEY", "sshKeyPassphrase": "SECRET-PASS",
		"sudoPassword": "SECRET-SUDO", "token": "ert_SECRET-TOKEN-0123456789",
	}
	try := func(k string, v any) (*winmod.Checked, error) {
		in := map[string]any{}
		for kk, vv := range ok {
			in[kk] = vv
		}
		if v == nil {
			delete(in, k)
		} else {
			in[k] = v
		}
		raw, _ := json.Marshal(in)
		return a.Validate(raw)
	}
	chk, err := try("sshPort", 22)
	if err != nil {
		t.Fatalf("a good request: %v", err)
	}
	if len(chk.Secrets) != 5 {
		t.Errorf("secrets: %d", len(chk.Secrets))
	}
	audit, _ := json.Marshal(chk.Audit)
	if strings.Contains(string(audit), "SECRET") || strings.Contains(string(chk.Params), "SECRET") {
		t.Fatalf("a secret is in the audit copy or the stored parameters: %s %s", audit, chk.Params)
	}
	for k, v := range map[string]any{
		"sshAddress": "guest.example.com", "sshHostKey": "MD5:aa", "sshPort": 70000, "serverUrl": "http://x", "curlPin": "sha256//x",
		"installId": "no", "token": nil, "sshAddress2": nil,
	} {
		if k == "sshAddress2" {
			continue
		}
		if _, err := try(k, v); err == nil {
			t.Errorf("%s = %v was accepted", k, v)
		}
	}
	for _, bad := range []string{"10.0.0.1:22", "10.0.0.1/8", "[::1]", "10.0.0.1 ; id", "'10.0.0.1'", "fe80::1%a'b"} {
		if _, err := try("sshAddress", bad); err == nil {
			t.Errorf("sshAddress %q was accepted", bad)
		}
	}
	if _, err := try("sshAddress", "fe80::1%vEthernet (Int)"); err != nil {
		t.Errorf("a link-local address with its interface: %v", err)
	}
	for name, d := range map[string]string{
		hvaccess.ActionVMAgentSSHProbe:        `{"address":"10.77.0.12","port":22,"banner":"SSH-2.0-x","hostKey":"` + key + `"}`,
		hvaccess.ActionVMAgentSSHPreflight:    `{"ok":true,"vmId":"x","os":"linux"}`,
		hvaccess.ActionVMAgentSSHCleanup:      `{"ok":true,"removed":2}`,
		hvaccess.ActionVMAgentInstallSSHStart: `{"opId":"a","installId":"a"}`,
	} {
		act := action(t, name)
		if _, err := act.Decode(json.RawMessage(d)); err != nil {
			t.Errorf("%s: %v", name, err)
		}
		if _, err := act.Decode(json.RawMessage(strings.TrimSuffix(d, "}") + `,"password":"x"}`)); err == nil {
			t.Errorf("%s accepted an unknown field", name)
		}
	}
}

// The install's safety timer (the EasyRMM-InstallClean task) is removed with the install task when the installer ends, and a check names
// what is there of the agents and the other names the agents use. The scripts run in a guest, so these read the text that is pinned.
func TestTheInstallLeavesNoCleanTaskAndTheCheckTriesEveryName(t *testing.T) {
	start, err := scriptFS.ReadFile("scripts/vm_agent_install_start.ps1")
	if err != nil {
		t.Fatal(err)
	}
	if !strings.Contains(string(start), "Unregister-ScheduledTask -TaskName ('EasyRMM-InstallClean-' + $fn_cfg.id.Substring(0, 8))") {
		t.Error("the installer's own script does not remove the clean-up task when its work is done")
	}
	pre, err := scriptFS.ReadFile("scripts/vm_agent_preflight.ps1")
	if err != nil {
		t.Fatal(err)
	}
	for _, want := range []string{"checking_other_dns", "checking_other_route", "checking_other_tls", "partially_installed", "EasyPatchAgent",
		"(Get-Text $p 'alsoUrls')"} {
		if !strings.Contains(string(pre), want) {
			t.Errorf("the check's script lacks %q", want)
		}
	}
	for _, name := range []string{"vm_agent_preflight", "vm_agent_ssh_preflight"} {
		found := false
		for _, p := range action(t, name).Params {
			found = found || p.Name == "alsoUrls"
		}
		if !found {
			t.Errorf("%s does not take the other names", name)
		}
	}
}

// A guest's report is its own word (the proof's I10: hostile values in the guest's data exchange). Whatever the host sends, the stored probe
// holds a short name and addresses, with no line break or other control character; markup stays text, for the page to show as text.
func TestAHostileGuestReportIsBoundedBeforeItIsStored(t *testing.T) {
	hostile := "<img src=x onerror=alert(1)>\r\n<script>alert(2)</script>" + strings.Repeat("A", 600) + "\x1b[31m"
	in, err := json.Marshal(ProbeResult{OSHint: "windows", GuestName: hostile, Addresses: append([]string{hostile, "10.0.0.5\n"}, make([]string, 30)...), VerifiedAddresses: []string{"10.77.0.11"}, VMState: "running", Contact: true})
	if err != nil {
		t.Fatal(err)
	}
	out, err := action(t, "vm_agent_probe").Decode(in)
	if err != nil {
		t.Fatal(err)
	}
	var r ProbeResult
	if err := json.Unmarshal(out, &r); err != nil {
		t.Fatal(err)
	}
	if len([]rune(r.GuestName)) > maxGuestName || strings.ContainsAny(r.GuestName, "\r\n\x1b") || !strings.HasPrefix(r.GuestName, "<img src=x") {
		t.Errorf("name %q", r.GuestName)
	}
	if len(r.Addresses) != 2 || len(r.Addresses[0]) > maxGuestAddress || r.Addresses[1] != "10.0.0.5" {
		t.Errorf("addresses %q", r.Addresses)
	}
	if _, err := action(t, "vm_agent_probe").Decode([]byte(`{"osHint":"windows","extra":1}`)); err == nil {
		t.Error("an unknown field was accepted")
	}
}

// Windows PowerShell 5.1 wraps an exception from a .NET method call in a MethodInvocationException. The other-names probe must
// unwrap it before it asks for a WebException, or an HTTP error answer (a 403 from the server) is reported as a TLS failure.
func TestOtherNamesProbeUnwrapsTheMethodInvocationException(t *testing.T) {
	n := 0
	for _, a := range catalog(t).Actions() {
		if a.IsNative() || !strings.Contains(a.Script, "checking_other_tls") {
			continue
		}
		n++
		if strings.Contains(a.Script, "$_.Exception -is [Net.WebException]") {
			t.Errorf("%s tests the wrapped exception for a WebException", a.Name)
		}
		unwrap := strings.Index(a.Script, "-is [Management.Automation.MethodInvocationException]")
		web := strings.Index(a.Script, "$fn_oerr -is [Net.WebException]")
		if unwrap < 0 || web < 0 || unwrap > web {
			t.Errorf("%s does not unwrap MethodInvocationException before the WebException test", a.Name)
		}
	}
	if n == 0 {
		t.Fatal("no script holds the other-names probe")
	}
}
