package hvssh

import (
	"bytes"
	"context"
	"encoding/json"
	"net/netip"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

var ctx = context.Background()

// noSecrets fails the test when any text holds one of the secrets of the run.
func noSecrets(t *testing.T, what, text string, secrets ...string) {
	t.Helper()
	for _, s := range secrets {
		if s != "" && strings.Contains(text, s) {
			t.Errorf("%s holds a secret (%d bytes of it)", what, len(s))
		}
	}
}

var allSecrets = []string{hostPW, sudoPW, tokenValue}

func preflight(t *testing.T, g *fakeGuest, m *Manager, over map[string]any) result {
	t.Helper()
	r := parse(t, m.PreflightHandler(ctx, preflightParams(g, over)))
	noSecrets(t, "the preflight result", r.raw, allSecrets...)
	return r
}

func install(t *testing.T, g *fakeGuest, m *Manager, over map[string]any) result {
	t.Helper()
	r := parse(t, m.InstallHandler(ctx, installParams(g, over)))
	noSecrets(t, "the install result", r.raw, allSecrets...)
	return r
}

func redOf(t *testing.T, r result) (step, code, address string) {
	t.Helper()
	if !r.OK {
		t.Fatalf("the check failed outright: %s %s", r.Code, r.Message)
	}
	var d hvaccess.VMAgentSSHPreflightResult
	if err := json.Unmarshal(r.Data, &d); err != nil {
		t.Fatal(err)
	}
	if d.Ok {
		return "", "", ""
	}
	return d.Step, d.Code, d.Address
}

func TestProbeReadsTheKeyAndSendsNothing(t *testing.T) {
	g := newGuest(t)
	m, dialed := g.manager(newHostView())
	r := parse(t, m.ProbeHandler(ctx, params(t, map[string]any{"vmId": testVM, "sshAddress": guestAddr})))
	if !r.OK {
		t.Fatalf("probe: %s %s", r.Code, r.Message)
	}
	var d hvaccess.VMAgentSSHProbeResult
	if err := json.Unmarshal(r.Data, &d); err != nil {
		t.Fatal(err)
	}
	if d.HostKey != g.fingerprint() || d.Address != guestAddr || d.Port != 22 || !strings.HasPrefix(d.Banner, "SSH-2.0-OpenSSH_9.2") {
		t.Errorf("probe = %+v", d)
	}
	if g.authCount() != 0 {
		t.Error("the probe tried to authenticate")
	}
	if cmds, _, _, _ := g.snapshot(); len(cmds) != 0 {
		t.Errorf("the probe ran %v", cmds)
	}
	if len(*dialed) != 1 || (*dialed)[0] != netip.MustParseAddrPort(guestAddr+":22") {
		t.Errorf("dialed %v", *dialed)
	}
}

func TestProbeBannerIsCutAndCleaned(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.banner = "SSH-2.0-<script>alert(1)</script>" + strings.Repeat("x", 150) })
	m, _ := g.manager(newHostView())
	r := parse(t, m.ProbeHandler(ctx, params(t, map[string]any{"vmId": testVM, "sshAddress": guestAddr})))
	var d hvaccess.VMAgentSSHProbeResult
	_ = json.Unmarshal(r.Data, &d)
	if len(d.Banner) > maxBanner {
		t.Errorf("banner is %d long", len(d.Banner))
	}
}

func TestPreflightGreenWithPassword(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	r := preflight(t, g, m, nil)
	if step, code, _ := redOf(t, r); code != "" {
		t.Fatalf("red at %s: %s", step, code)
	}
	var d hvaccess.VMAgentSSHPreflightResult
	_ = json.Unmarshal(r.Data, &d)
	if d.VMID != testVM || d.OS != "linux" {
		t.Errorf("result = %+v", d)
	}
	cmds, _, files, _ := g.snapshot()
	if len(files) != 0 {
		t.Errorf("the check wrote %v", files)
	}
	for _, c := range cmds {
		if strings.Contains(c, "easyrmm-install") {
			t.Errorf("the check ran %q", c)
		}
	}
}

func TestHostKeyChangedSendsNothing(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	other := newGuest(t)
	for name, run := range map[string]func() result{
		"preflight": func() result {
			return parse(t, m.PreflightHandler(ctx, preflightParams(g, map[string]any{"sshHostKey": other.fingerprint()})))
		},
		"install": func() result {
			return parse(t, m.InstallHandler(ctx, installParams(g, map[string]any{"sshHostKey": other.fingerprint()})))
		},
		"cleanup": func() result {
			return parse(t, m.CleanupHandler(ctx, params(t, map[string]any{"vmId": testVM, "installId": installID, "sshAddress": guestAddr,
				"sshHostKey": other.fingerprint(), "guestUser": userName, "guestPassword": hostPW})))
		},
	} {
		r := run()
		if r.OK || r.Code != "host_key_changed" {
			t.Errorf("%s: %+v", name, r)
		}
		noSecrets(t, name, r.raw, allSecrets...)
	}
	if g.authCount() != 0 {
		t.Error("a credential was offered to a host whose key did not match")
	}
}

func TestWrongPasswordHasItsOwnMessage(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	r := preflight(t, g, m, map[string]any{"guestPassword": "not-it-" + hostPW})
	if r.OK || r.Code != "guest_auth_failed" {
		t.Fatalf("%+v", r)
	}
	if !strings.Contains(r.Message, "did not accept that account or password") {
		t.Errorf("message %q", r.Message)
	}
}

func TestWrongSudoPasswordHasItsOwnMessage(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	r := preflight(t, g, m, map[string]any{"sudoPassword": "wrong"})
	step, code, _ := redOf(t, r)
	if step != "sudo" || code != "sudo_password_wrong" {
		t.Errorf("step %q code %q", step, code)
	}
	if hvaccess.Refusals["sudo_password_wrong"] == hvaccess.Refusals["guest_auth_failed"] {
		t.Error("the two refusals share a sentence")
	}
	// The install refuses with the same code and writes nothing.
	ri := install(t, g, m, map[string]any{"sudoPassword": "wrong"})
	if ri.OK || ri.Code != "sudo_password_wrong" {
		t.Errorf("install: %+v", ri)
	}
	if _, _, files, _ := g.snapshot(); len(files) != 0 {
		t.Errorf("wrote %v", files)
	}
}

func TestSudoDefaultsToTheLoginPasswordAndNoSudoIsSaid(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.sudoSecret = hostPW })
	m, _ := g.manager(newHostView())
	if _, code, _ := redOf(t, preflight(t, g, m, map[string]any{"sudoPassword": nil})); code != "" {
		t.Errorf("the login password was not used for sudo: %s", code)
	}
	g.tune(func(g *fakeGuest) { g.sudoers = false })
	if step, code, _ := redOf(t, preflight(t, g, m, map[string]any{"sudoPassword": nil})); step != "sudo" || code != "no_sudo" {
		t.Errorf("step %q code %q", step, code)
	}
}

func TestRootAndNoPasswordSudo(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.uid = "0" })
	m, _ := g.manager(newHostView())
	r := install(t, g, m, map[string]any{"sudoPassword": nil})
	if !r.OK {
		t.Fatalf("root: %+v", r)
	}
	for _, c := range func() []string { c, _, _, _ := g.snapshot(); return c }() {
		if strings.Contains(c, "sudo") && c != "sudo -n true" {
			t.Errorf("root used sudo: %q", c)
		}
	}

	g2 := newGuest(t)
	g2.tune(func(g *fakeGuest) { g.noPass = true })
	m2, _ := g2.manager(newHostView())
	if r := install(t, g2, m2, map[string]any{"sudoPassword": nil}); !r.OK {
		t.Fatalf("nopasswd: %+v", r)
	}
	_, stdins, files, _ := g2.snapshot()
	if got := files["/run/easyrmm-install-ab12cd34.tok"]; got != tokenValue+"\n" {
		t.Errorf("the token file holds %d bytes", len(got))
	}
	for _, in := range stdins {
		if bytes.Contains(in, []byte(sudoPW)) || bytes.Contains(in, []byte(hostPW)) {
			t.Error("a password was sent to a guest that needs none")
		}
	}
}

func TestKeyAuthentication(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.password = "" })
	m, _ := g.manager(newHostView())

	plain, pub := pemOf(t, "")
	g.tune(func(g *fakeGuest) { g.authKey = pub })
	r := preflight(t, g, m, map[string]any{"guestPassword": nil, "sshPrivateKey": plain})
	if _, code, _ := redOf(t, r); code != "" {
		t.Errorf("key auth: %s", code)
	}

	enc, pub2 := pemOf(t, "pass-phrase-x")
	g.tune(func(g *fakeGuest) { g.authKey = pub2 })
	r = preflight(t, g, m, map[string]any{"guestPassword": nil, "sshPrivateKey": enc, "sshKeyPassphrase": "pass-phrase-x"})
	if _, code, _ := redOf(t, r); code != "" {
		t.Errorf("encrypted key auth: %s", code)
	}
	noSecrets(t, "the result", r.raw, enc, "pass-phrase-x")

	// An encrypted key with no passphrase, and a key that is not one.
	for name, key := range map[string]string{"no passphrase": enc, "not a key": "bm90IGEga2V5", "not base64": "%%%"} {
		r := preflight(t, g, m, map[string]any{"guestPassword": nil, "sshPrivateKey": key})
		if r.OK || r.Code != "ssh_key_invalid" {
			t.Errorf("%s: %+v", name, r)
		}
	}
	// A key the guest does not know.
	other, _ := pemOf(t, "")
	if r := preflight(t, g, m, map[string]any{"guestPassword": nil, "sshPrivateKey": other}); r.OK || r.Code != "guest_auth_failed" {
		t.Errorf("unknown key: %+v", r)
	}
}

func TestChecksNameTheirStepAndCode(t *testing.T) {
	cases := []struct {
		name       string
		set        func(*fakeGuest)
		step, code string
		address    string
	}{
		{"no systemd", func(g *fakeGuest) { g.hasSystemd = false }, "system", "guest_not_supported", ""},
		{"an agent is there", func(g *fakeGuest) { g.hasAgent = true }, "agent", "already_installed", ""},
		{"no curl, no wget", func(g *fakeGuest) { g.hasCurl = false }, "tools", "no_curl", ""},
		{"no dns", func(g *fakeGuest) { g.reachStatus = 6 }, "server", "guest_no_dns", "rmm.example.com"},
		{"no route", func(g *fakeGuest) { g.reachStatus = 7 }, "server", "guest_no_route", "rmm.example.com"},
		{"timeout", func(g *fakeGuest) { g.reachStatus = 28 }, "server", "guest_no_route", "rmm.example.com"},
		{"tls", func(g *fakeGuest) { g.reachStatus = 60 }, "server", "guest_tls_refused", "rmm.example.com"},
		{"pin mismatch", func(g *fakeGuest) { g.reachStatus = 90 }, "server", "guest_tls_refused", "rmm.example.com"},
		{"proxy", func(g *fakeGuest) { g.reachStatus = 5 }, "server", "guest_proxy_required", "rmm.example.com"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			g := newGuest(t)
			g.tune(c.set)
			m, _ := g.manager(newHostView())
			step, code, addr := redOf(t, preflight(t, g, m, nil))
			if step != c.step || code != c.code || addr != c.address {
				t.Errorf("got %q %q %q", step, code, addr)
			}
		})
	}
}

// The agents the install puts in use other names than the server address (the patching engine, MeshCentral): the check tries each from the
// guest, and a name it cannot look up is named in the answer (the rc.33 proof: the EasyPatch agent failed on a name the guest could not resolve).
func TestTheOtherNamesTheAgentsUseAreChecked(t *testing.T) {
	const also = "https://easypatch.example.com https://mesh.example.com:4443"
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	if step, code, _ := redOf(t, preflight(t, g, m, map[string]any{"alsoUrls": also})); step != "" || code != "" {
		t.Errorf("every name reachable: %q %q", step, code)
	}
	for _, tc := range []struct{ host, code, address string }{
		{"easypatch.example.com", "guest_no_dns", "easypatch.example.com"},
		{"mesh.example.com", "guest_no_dns", "mesh.example.com:4443"},
	} {
		g2 := newGuest(t)
		g2.tune(func(g *fakeGuest) { g.reachStatus, g.reachHost = 6, tc.host })
		m2, _ := g2.manager(newHostView())
		if step, code, addr := redOf(t, preflight(t, g2, m2, map[string]any{"alsoUrls": also})); step != "other_server" || code != tc.code || addr != tc.address {
			t.Errorf("%s: %q %q %q", tc.host, step, code, addr)
		}
	}
	for _, bad := range []string{"http://x.example.com", "https://a.example.com https://b.example.com https://c.example.com https://d.example.com https://e.example.com", "https://x/$(id)"} {
		if r := preflight(t, g, m, map[string]any{"alsoUrls": bad}); r.OK || r.Code != "bad_params" {
			t.Errorf("%q: %+v", bad, r)
		}
	}
}

// Part of the agents on the machine is not "already installed": the install goes on and the answer says it will repair (a removed device
// once left the patch agent behind, and every new check said already_installed).
func TestAPartialInstallIsRepairedNotRefused(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.hasPartial = true })
	m, _ := g.manager(newHostView())
	r := preflight(t, g, m, nil)
	var d hvaccess.VMAgentSSHPreflightResult
	if err := json.Unmarshal(r.Data, &d); err != nil {
		t.Fatal(err)
	}
	if !r.OK || !d.Ok || d.Step != "agent" || d.Code != "partially_installed" {
		t.Errorf("%+v", d)
	}
	if r := install(t, g, m, nil); !r.OK {
		t.Errorf("the install over a partial one: %+v", r)
	}
	g2 := newGuest(t)
	g2.tune(func(g *fakeGuest) { g.hasAgent = true })
	m2, _ := g2.manager(newHostView())
	if step, code, _ := redOf(t, preflight(t, g2, m2, nil)); step != "agent" || code != "already_installed" {
		t.Errorf("an installed, running, enrolled agent: %q %q", step, code)
	}
}

func TestWgetWhenThereIsNoCurlButNotWithAPin(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.hasCurl, g.hasWget = false, true })
	m, _ := g.manager(newHostView())
	if _, code, _ := redOf(t, preflight(t, g, m, nil)); code != "" {
		t.Errorf("wget alone: %s", code)
	}
	pin := "sha256//" + strings.Repeat("A", 43) + "="
	if step, code, _ := redOf(t, preflight(t, g, m, map[string]any{"curlPin": pin})); step != "tools" || code != "no_curl" {
		t.Errorf("a pin needs curl: %q %q", step, code)
	}
}

func TestInstallOrderAndWhereTheSecretsGo(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	pin := "sha256//" + strings.Repeat("B", 43) + "="
	r := install(t, g, m, map[string]any{"curlPin": pin})
	if !r.OK {
		t.Fatalf("%+v", r)
	}
	var d hvaccess.VMAgentInstallSSHStartResult
	_ = json.Unmarshal(r.Data, &d)
	if d.InstallID != installID || d.OpID != installID {
		t.Errorf("result %+v", d)
	}
	cmds, stdins, files, order := g.snapshot()
	if strings.Join(order, ",") != "script,timer,token,unit" {
		t.Errorf("order %v: the token file must be written last and the unit started after it", order)
	}
	// No secret is on any command line.
	for _, c := range cmds {
		noSecrets(t, "a command line", c, allSecrets...)
	}
	// The sudo password is the first line of the input of every elevated command, and the payload follows it.
	for i, c := range cmds {
		if strings.HasPrefix(c, "env LC_ALL=C sudo -k -S -p '' ") && !bytes.HasPrefix(stdins[i], []byte(sudoPW+"\n")) {
			t.Errorf("%q: standard input does not begin with the sudo password line", c)
		}
	}
	script := files["/run/easyrmm-install-ab12cd34.sh"]
	if !strings.Contains(script, "--pinnedpubkey '"+pin+"'") || !strings.Contains(script, serverURL+"/api/agent/v1/install.sh") {
		t.Errorf("the script does not fetch the documented install.sh with the pin:\n%s", script)
	}
	noSecrets(t, "the script", script, allSecrets...)
	if got := files["/run/easyrmm-install-ab12cd34.tok"]; got != tokenValue+"\n" {
		t.Errorf("the token file holds %q", got)
	}
	if !strings.Contains(script, `rm -f "$TOK"`) || strings.Index(script, `rm -f "$TOK"`) > strings.Index(script, "install.sh") {
		t.Error("the script must delete the token file before it runs anything")
	}
}

func TestInstallFailureRemovesTheFiles(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.failUnit = true })
	m, _ := g.manager(newHostView())
	r := install(t, g, m, nil)
	if r.OK || r.Code != "install_failed" {
		t.Fatalf("%+v", r)
	}
	if _, _, files, _ := g.snapshot(); len(files) != 0 {
		t.Errorf("a failed start left %v", files)
	}
}

func TestInstallRefusesWhatTheCheckRefuses(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.hasAgent = true })
	m, _ := g.manager(newHostView())
	r := install(t, g, m, nil)
	if r.OK || r.Code != "already_installed" {
		t.Fatalf("%+v", r)
	}
	if _, _, files, _ := g.snapshot(); len(files) != 0 {
		t.Errorf("wrote %v", files)
	}
}

func TestCleanupTouchesOnlyThisInstall(t *testing.T) {
	g := newGuest(t)
	g.tune(func(g *fakeGuest) { g.files["/run/easyrmm-install-ab12cd34.tok"] = "x" })
	g.tune(func(g *fakeGuest) { g.files["/run/easyrmm-install-ab12cd34.sh"] = "x" })
	g.tune(func(g *fakeGuest) { g.files["/run/easyrmm-install-ffffffff.sh"] = "another install" })
	m, _ := g.manager(newHostView())
	r := parse(t, m.CleanupHandler(ctx, params(t, map[string]any{"vmId": testVM, "installId": installID, "sshAddress": guestAddr,
		"sshHostKey": g.fingerprint(), "guestUser": userName, "guestPassword": hostPW, "sudoPassword": sudoPW})))
	if !r.OK {
		t.Fatalf("%+v", r)
	}
	var d hvaccess.VMAgentSSHCleanupResult
	_ = json.Unmarshal(r.Data, &d)
	if !d.Ok {
		t.Errorf("%+v", d)
	}
	cmds, _, files, _ := g.snapshot()
	if len(files) != 1 || files["/run/easyrmm-install-ffffffff.sh"] == "" {
		t.Errorf("files left: %v", files)
	}
	for _, c := range cmds {
		if strings.Contains(c, "easyrmm-agent") || strings.Contains(c, "/usr/local/bin") {
			t.Errorf("the clean-up names the agent: %q", c)
		}
		noSecrets(t, "a command line", c, allSecrets...)
	}
}

func TestEveryRefusalOfTheAddressRulesHappensBeforeAnyDial(t *testing.T) {
	h := newHostView()
	otherVMHost := newHostView()
	otherVMHost.snap.VM.ID = otherVM
	private := newHostView()
	private.snap.VM.Adapters[0].SwitchType = "private"
	unconnected := newHostView()
	unconnected.snap.Ifs = unconnected.snap.Ifs[1:] // the host has no interface on the VM's switch
	cases := []struct {
		name string
		host *hostView
		addr string
		port int
		vm   string
		deny []netip.Addr
		want string
	}{
		{"loopback", h, "127.0.0.1", 22, testVM, nil, "target_not_vm_address"},
		{"loopback v6", h, "::1", 22, testVM, nil, "target_not_vm_address"},
		{"cloud metadata", h, "169.254.169.254", 22, testVM, nil, "target_not_vm_address"},
		{"the host's own address", h, "10.77.0.1", 22, testVM, nil, "target_not_vm_address"},
		{"the host's other interface", h, "172.16.0.85", 22, testVM, nil, "target_not_vm_address"},
		{"the server", h, guestAddr, 22, testVM, []netip.Addr{netip.MustParseAddr(guestAddr)}, "target_not_vm_address"},
		{"another machine's address", h, "10.77.0.99", 22, testVM, nil, "target_not_vm_address"},
		{"an address no one has", h, "10.77.0.77", 22, testVM, nil, "address_unknown"},
		{"a name", h, "guest.example.com", 22, testVM, nil, "target_not_vm_address"},
		{"an address with a port", h, guestAddr + ":22", 22, testVM, nil, "target_not_vm_address"},
		{"an IPv4-mapped address", h, "::ffff:10.77.0.12", 22, testVM, nil, "target_not_vm_address"},
		{"the console's port", h, guestAddr, 2179, testVM, nil, "target_not_vm_address"},
		{"port 70000", h, guestAddr, 70000, testVM, nil, "target_not_vm_address"},
		{"a VM this host does not have", otherVMHost, guestAddr, 22, testVM, nil, "not_found"},
		{"a private switch", private, guestAddr, 22, testVM, nil, "no_host_path"},
		{"no host interface on the switch", unconnected, guestAddr, 22, testVM, nil, "no_host_path"},
	}
	for _, c := range cases {
		t.Run(c.name, func(t *testing.T) {
			g := newGuest(t)
			m, dialed := g.manager(c.host, c.deny...)
			over := map[string]any{"sshAddress": c.addr, "sshPort": c.port, "vmId": c.vm}
			for kind, line := range map[string]string{
				"probe":     m.ProbeHandler(ctx, params(t, map[string]any{"vmId": c.vm, "sshAddress": c.addr, "sshPort": c.port})),
				"preflight": m.PreflightHandler(ctx, preflightParams(g, over)),
				"install":   m.InstallHandler(ctx, installParams(g, over)),
			} {
				r := parse(t, line)
				if r.OK || (r.Code != c.want && (c.port != 70000 || r.Code != "bad_params")) {
					t.Errorf("%s: %+v, want %s", kind, r, c.want)
				}
				noSecrets(t, kind, r.raw, allSecrets...)
			}
			if len(*dialed) != 0 || g.authCount() != 0 {
				t.Errorf("dialed %v", *dialed)
			}
		})
	}
}

func TestTheHostIsNeverToldToResolveAName(t *testing.T) {
	// A name is not an address: ParseGuestAddress refuses it, and the dial is made from a netip.AddrPort alone.
	g := newGuest(t)
	m, dialed := g.manager(newHostView())
	_ = m.ProbeHandler(ctx, params(t, map[string]any{"vmId": testVM, "sshAddress": "localhost"}))
	if len(*dialed) != 0 {
		t.Error("a name was dialed")
	}
}

func TestBadParametersAreRefused(t *testing.T) {
	g := newGuest(t)
	m, _ := g.manager(newHostView())
	bad := map[string]map[string]any{
		"unknown field":   {"extra": 1},
		"http, not https": {"serverUrl": "http://rmm.example.com"},
		"quote in url":    {"serverUrl": "https://a'b"},
		"bad pin":         {"curlPin": "sha256//x"},
		"no user":         {"guestUser": ""},
		"no password":     {"guestPassword": nil, "sudoPassword": nil},
		"bad host key":    {"sshHostKey": "MD5:aa"},
		"bad vm id":       {"vmId": "../etc"},
	}
	for name, over := range bad {
		if r := parse(t, m.PreflightHandler(ctx, preflightParams(g, over))); r.OK || r.Code != "bad_params" {
			t.Errorf("preflight %s: %+v", name, r)
		}
	}
	for name, over := range map[string]map[string]any{
		"short token":  {"token": "short"},
		"bad install":  {"installId": "../../x"},
		"upper-case":   {"installId": strings.ToUpper(installID)},
		"unknown":      {"extra": 1},
		"quote in pin": {"curlPin": "sha256//'; rm -rf /"},
	} {
		if r := parse(t, m.InstallHandler(ctx, installParams(g, over))); r.OK || r.Code != "bad_params" {
			t.Errorf("install %s: %+v", name, r)
		}
	}
	if _, _, files, _ := g.snapshot(); len(files) != 0 || g.authCount() != 0 {
		t.Error("a bad request reached the guest")
	}
}

func TestNothingAnswersSSH(t *testing.T) {
	g := newGuest(t)
	_ = g.ln.Close()
	m, _ := g.manager(newHostView())
	r := preflight(t, g, m, nil)
	if r.OK || r.Code != "ssh_unreachable" {
		t.Errorf("%+v", r)
	}
	if r := parse(t, m.ProbeHandler(ctx, params(t, map[string]any{"vmId": testVM, "sshAddress": guestAddr}))); r.OK || r.Code != "ssh_unreachable" {
		t.Errorf("probe %+v", r)
	}
}

func TestErrorScrubTakesOutEverySecret(t *testing.T) {
	pem, _ := pemOf(t, "")
	pass := "pass-phrase-x"
	sc := newScrubber(userName, []byte(hostPW), []byte(pem), []byte(pass), []byte(sudoPW), []byte(tokenValue))
	for _, msg := range []string{
		"ssh: handshake failed for " + userName + " with " + hostPW,
		"sudo: " + sudoPW + " rejected; token=" + tokenValue,
		"key " + pem + " and " + pass,
		strings.Repeat(hostPW+" ", 3),
	} {
		got := sc.text(msg)
		noSecrets(t, "the scrubbed text", got, userName, hostPW, pem, pass, sudoPW, tokenValue)
		if !strings.Contains(got, "***") {
			t.Errorf("nothing was replaced in %q", msg)
		}
	}
	dec, _ := base64Decode(pem)
	for _, line := range strings.Split(dec, "\n") {
		if line != "" && strings.Contains(sc.text(line), line) {
			t.Errorf("a line of the key survives the scrub: %q", line)
		}
	}
}

func TestSudoFailureAndReachTables(t *testing.T) {
	for in, want := range map[string]string{
		"sudo: 1 incorrect password attempt":           "sudo_password_wrong",
		"Sorry, try again.":                            "sudo_password_wrong",
		"sudo: no password was provided":               "sudo_password_wrong",
		"hvtest is not in the sudoers file.":           "no_sudo",
		"Sorry, user hvtest may not run sudo on host.": "no_sudo",
		"": "no_sudo",
	} {
		if got := sudoFailure(in); got != want {
			t.Errorf("sudoFailure(%q) = %s, want %s", in, got, want)
		}
	}
	if reachCode(true, 0) != "" || reachCode(false, 8) != "" || reachCode(false, 4) != "guest_no_route" || reachCode(false, 5) != "guest_tls_refused" || reachCode(true, 99) != "guest_no_route" {
		t.Error("the reach table is off")
	}
}
