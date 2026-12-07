//go:build integration

package agentinstall

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/hvaccess"
)

const (
	linuxKey    = "SHA256:" + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/AbCdE"
	linuxPin    = "sha256//" + "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789+/AbCdE" + "="
	linuxPW     = "Lin-ux-LOGIN-SECRET"
	linuxSudo   = "Lin-ux-SUDO-SECRET"
	linuxPEM    = "TElOVVgtUFJJVkFURS1LRVktU0VDUkVU"
	linuxPhrase = "Lin-ux-PHRASE-SECRET"
)

func (f *fix) linuxFix() {
	f.svc.SetAddresses(func() []Address {
		return []Address{{URL: serverURL, KeyPin: strings.Repeat("ab", 32), CurlPin: linuxPin}, {URL: "https://10.0.0.5"}}
	})
}

func linuxSSH() *SSH {
	return &SSH{Address: "10.77.0.12", HostKey: linuxKey, SudoPassword: hvaccess.Secret(linuxSudo)}
}

func (f *fix) greenLinux(host uuid.UUID, vmID string) uuid.UUID {
	f.t.Helper()
	run := uuid.New()
	at := time.Now()
	data, _ := json.Marshal(map[string]any{"ok": true, "vmId": vmID, "os": "linux"})
	f.jobs.results[run] = RunResult{Device: host, Action: actionSSHPreflight, Done: true, OK: true, FinishedAt: &at, Data: data}
	return run
}

func (f *fix) linuxRequest(run uuid.UUID) InstallInput {
	return InstallInput{Host: f.host, VMID: f.vm, CheckRun: run, SiteID: f.site2, ServerURL: serverURL, OS: "linux",
		Account: Account{User: "hvtest", Password: hvaccess.Secret(linuxPW)}, SSH: linuxSSH(), Confirm: "install:web-01"}
}

func TestLinuxProbeAsksTheAgentForTheKey(t *testing.T) {
	f := newFix(t)
	run, err := f.svc.ProbeSSH(f.ctx, f.admin, f.host, f.vm, "10.77.0.12", 0)
	if err != nil || run == uuid.Nil {
		t.Fatal(err)
	}
	c := f.jobs.last(actionSSHProbe)
	if c == nil || c.params["sshAddress"] != "10.77.0.12" || c.params["vmId"] != f.vm || c.confirm != "" {
		t.Fatalf("%+v", c)
	}
	if _, ok := c.params["sshPort"]; ok {
		t.Error("a port nobody typed was sent")
	}
	if _, err := f.svc.ProbeSSH(f.ctx, f.admin, f.host, f.vm, "10.77.0.12", 2179); code(err) != "validation_failed" {
		t.Errorf("the console's port: %v", err)
	}
	for _, bad := range []string{"guest.example.com", "10.0.0.1:22", "", "10.0.0.1/8"} {
		if _, err := f.svc.ProbeSSH(f.ctx, f.admin, f.host, f.vm, bad, 22); code(err) != "validation_failed" {
			t.Errorf("%q: %v", bad, err)
		}
	}
	if _, err := f.svc.ProbeSSH(f.ctx, f.tech, f.host, f.vm, "10.77.0.12", 22); err == nil {
		t.Error("a technician probed")
	}
	if _, err := f.svc.ProbeSSH(f.ctx, f.otherAdmin, f.host, f.vm, "10.77.0.12", 22); err == nil {
		t.Error("another organization probed")
	}
	f.inventory(f.host, f.vm, "web-01", "off")
	if _, err := f.svc.ProbeSSH(f.ctx, f.admin, f.host, f.vm, "10.77.0.12", 22); code(err) != "vm_not_running" {
		t.Errorf("a VM that is off: %v", err)
	}
}

func TestLinuxCheckStartsTheNativePreflight(t *testing.T) {
	f := newFix(t)
	f.linuxFix()
	in := CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, OS: "linux", Account: Account{User: "hvtest", Password: hvaccess.Secret(linuxPW)},
		SSH: &SSH{Address: "10.77.0.12", Port: 2222, HostKey: linuxKey, PrivateKey: hvaccess.Secret(linuxPEM), KeyPassphrase: hvaccess.Secret(linuxPhrase), SudoPassword: hvaccess.Secret(linuxSudo)}}
	if _, err := f.svc.Check(f.ctx, f.admin, in); err != nil {
		t.Fatal(err)
	}
	c := f.jobs.last(actionSSHPreflight)
	if c == nil || f.jobs.count(actionPreflight) != 0 {
		t.Fatalf("%+v", c)
	}
	for k, want := range map[string]any{"vmId": f.vm, "serverUrl": serverURL, "curlPin": linuxPin, "sshAddress": "10.77.0.12", "sshPort": float64(2222), "sshHostKey": linuxKey,
		"guestUser": "hvtest", "guestPassword": linuxPW, "sshPrivateKey": linuxPEM, "sshKeyPassphrase": linuxPhrase, "sudoPassword": linuxSudo} {
		if c.params[k] != want {
			t.Errorf("param %s = %v, want %v", k, c.params[k], want)
		}
	}
	if _, ok := c.params["keyPin"]; ok {
		t.Error("the Windows pin went to a Linux guest")
	}
	if f.count(`SELECT count(*) FROM hyperv_agent_installs`) != 0 || f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 {
		t.Fatal("a check made a row or a token")
	}
	// What is plainly wrong is refused before the host is asked.
	good := func() CheckInput {
		return CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, OS: "linux", Account: Account{User: "hvtest", Password: hvaccess.Secret(linuxPW)}, SSH: linuxSSH()}
	}
	for name, mod := range map[string]func(*CheckInput){
		"no ssh":            func(i *CheckInput) { i.SSH = nil },
		"a name":            func(i *CheckInput) { i.SSH.Address = "guest.example.com" },
		"a port":            func(i *CheckInput) { i.SSH.Address = "10.77.0.12:22" },
		"the console port":  func(i *CheckInput) { i.SSH.Port = 2179 },
		"no host key":       func(i *CheckInput) { i.SSH.HostKey = "" },
		"a md5 host key":    func(i *CheckInput) { i.SSH.HostKey = "MD5:aa" },
		"no password, key":  func(i *CheckInput) { i.Account.Password = nil },
		"a key that is not": func(i *CheckInput) { i.SSH.PrivateKey = hvaccess.Secret("-----BEGIN\nx") },
		"no user":           func(i *CheckInput) { i.Account.User = "" },
		"an unknown os":     func(i *CheckInput) { i.OS = "solaris" },
	} {
		in := good()
		mod(&in)
		before := f.jobs.count(actionSSHPreflight)
		if _, err := f.svc.Check(f.ctx, f.admin, in); code(err) != "validation_failed" || f.jobs.count(actionSSHPreflight) != before {
			t.Errorf("%s: %v", name, err)
		}
	}
	// A key alone is enough for the login.
	in = good()
	in.Account.Password, in.SSH.PrivateKey = nil, hvaccess.Secret(linuxPEM)
	if _, err := f.svc.Check(f.ctx, f.admin, in); err != nil {
		t.Errorf("a key alone: %v", err)
	}
	// The secrets of a request are zeroed once used.
	ssh := linuxSSH()
	ssh.PrivateKey = hvaccess.Secret(linuxPEM)
	if _, err := f.svc.Check(f.ctx, f.admin, CheckInput{Host: f.host, VMID: f.vm, ServerURL: serverURL, OS: "linux", Account: Account{User: "u"}, SSH: ssh}); err != nil {
		t.Fatal(err)
	}
	if strings.Trim(string(ssh.PrivateKey), "\x00") != "" || strings.Trim(string(ssh.SudoPassword), "\x00") != "" {
		t.Error("the secrets were not zeroed")
	}
}

func TestLinuxInstallStartsFromAGreenLinuxCheck(t *testing.T) {
	f := newFix(t)
	f.linuxFix()
	x, err := f.svc.Install(f.ctx, f.admin, f.linuxRequest(f.greenLinux(f.host, f.vm)))
	if err != nil {
		t.Fatal(err)
	}
	if x.State != hvaccess.InstallStateStarting || x.OS != "linux" || x.Address != "10.77.0.12" {
		t.Fatalf("%+v", x)
	}
	c := f.jobs.last(actionSSHStart)
	if c == nil || f.jobs.count(actionStart) != 0 || c.device != f.host || c.system || c.confirm != actionSSHStart+":web-01" {
		t.Fatalf("%+v", c)
	}
	token, _ := c.params["token"].(string)
	if !strings.HasPrefix(token, "ert_") {
		t.Fatalf("token %q", token)
	}
	for k, want := range map[string]any{"vmId": f.vm, "vmName": "web-01", "installId": x.ID.String(), "serverUrl": serverURL, "curlPin": linuxPin,
		"sshAddress": "10.77.0.12", "sshHostKey": linuxKey, "guestUser": "hvtest", "guestPassword": linuxPW, "sudoPassword": linuxSudo} {
		if c.params[k] != want {
			t.Errorf("param %s = %v, want %v", k, c.params[k], want)
		}
	}
	// Where it went and the key the operator confirmed are kept, as plain facts; no secret is.
	if f.text(`SELECT detail->>'hostKeyFingerprint' FROM hyperv_agent_installs WHERE id = $1`, x.ID) != linuxKey ||
		f.text(`SELECT detail->>'port' FROM hyperv_agent_installs WHERE id = $1`, x.ID) != "22" {
		t.Error("the address, port and key are not kept")
	}
	for _, table := range []string{"hyperv_agent_installs", "audit_log", "enrollment_tokens"} {
		dump := f.text(`SELECT coalesce(string_agg(t::text, ' '), '') FROM ` + table + ` t`)
		for _, secret := range []string{linuxPW, linuxSudo, token} {
			if strings.Contains(dump, secret) {
				t.Errorf("a secret is in %s", table)
			}
		}
	}
	// The host's answer moves it on: started is installing; a refused start with a key that changed is a failure with nothing to clean up.
	f.result(actionSSHStart, f.host, x.ID, true, map[string]any{"opId": x.ID.String(), "installId": x.ID.String()}, "")
	if f.state(x.ID) != hvaccess.InstallStateInstalling {
		t.Fatalf("state %s", f.state(x.ID))
	}
}

func TestLinuxInstallNeedsALinuxCheck(t *testing.T) {
	f := newFix(t)
	f.linuxFix()
	// A green Windows check does not start a Linux install, and the other way round.
	if _, err := f.svc.Install(f.ctx, f.admin, f.linuxRequest(f.green(f.host, f.vm))); code(err) != "check_needed" {
		t.Errorf("a Windows check: %v", err)
	}
	req := f.request(f.greenLinux(f.host, f.vm))
	if _, err := f.svc.Install(f.ctx, f.admin, req); code(err) != "check_needed" {
		t.Errorf("a Linux check for a Windows install: %v", err)
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 || f.count(`SELECT count(*) FROM hyperv_agent_installs`) != 0 {
		t.Error("a refused install made a row or a token")
	}
	// A red Linux check names its step and code.
	run := uuid.New()
	at := time.Now()
	data, _ := json.Marshal(map[string]any{"ok": false, "step": "sudo", "code": "sudo_password_wrong", "vmId": f.vm, "os": "linux"})
	f.jobs.results[run] = RunResult{Device: f.host, Action: actionSSHPreflight, Done: true, OK: true, FinishedAt: &at, Data: data}
	if _, err := f.svc.Install(f.ctx, f.admin, f.linuxRequest(run)); code(err) != "sudo_password_wrong" {
		t.Errorf("a red check: %v", err)
	}
	// A request that is plainly wrong never reaches the token.
	in := f.linuxRequest(f.greenLinux(f.host, f.vm))
	in.SSH.HostKey = "nope"
	if _, err := f.svc.Install(f.ctx, f.admin, in); code(err) != "validation_failed" {
		t.Errorf("a bad host key: %v", err)
	}
	if f.count(`SELECT count(*) FROM enrollment_tokens`) != 0 {
		t.Error("a bad request made a token")
	}
}

func TestLinuxFailedStartsAndTheirCleanUp(t *testing.T) {
	f := newFix(t)
	f.linuxFix()
	// A host key that changed, or a wrong password: nothing was written, so nothing is offered to clean up, and the token is revoked.
	for _, c := range []string{"host_key_changed", "guest_auth_failed", "sudo_password_wrong", "target_not_vm_address"} {
		x, err := f.svc.Install(f.ctx, f.admin, f.linuxRequest(f.greenLinux(f.host, f.vm)))
		if err != nil {
			t.Fatal(err)
		}
		f.result(actionSSHStart, f.host, x.ID, false, nil, c)
		got, _ := f.svc.Get(f.ctx, f.admin, x.ID)
		if got.State != hvaccess.InstallStateFailed || got.FailureCode != c || got.CleanupOffered || !f.tokenRevoked(x.ID) {
			t.Errorf("%s: %+v", c, got)
		}
	}
	// An install that ran something and failed offers a clean-up, which goes to the same address with the same key, whatever the request says.
	x, err := f.svc.Install(f.ctx, f.admin, f.linuxRequest(f.greenLinux(f.host, f.vm)))
	if err != nil {
		t.Fatal(err)
	}
	f.result(actionSSHStart, f.host, x.ID, false, nil, "install_failed")
	run, err := f.svc.Cleanup(f.ctx, f.admin, CleanupInput{ID: x.ID, Account: Account{User: "hvtest", Password: hvaccess.Secret(linuxPW)},
		SSH: &SSH{Address: "10.99.9.9", HostKey: "SHA256:" + strings.Repeat("Z", 43), SudoPassword: hvaccess.Secret(linuxSudo)}, Confirm: "cleanup:web-01"})
	if err != nil || run == uuid.Nil {
		t.Fatal(err)
	}
	c := f.jobs.last(actionSSHCleanup)
	if c == nil || f.jobs.count(actionCleanup) != 0 || c.confirm != actionSSHCleanup+":web-01" {
		t.Fatalf("%+v", c)
	}
	if c.params["sshAddress"] != "10.77.0.12" || c.params["sshHostKey"] != linuxKey || c.params["installId"] != x.ID.String() || c.params["sudoPassword"] != linuxSudo || c.params["guestPassword"] != linuxPW {
		t.Errorf("clean-up parameters: %v", c.params)
	}
	f.result(actionSSHCleanup, f.host, x.ID, true, map[string]any{"ok": true, "removed": 2}, "")
	if got, _ := f.svc.Get(f.ctx, f.admin, x.ID); got.CleanupOffered {
		t.Error("the clean-up is still offered after it worked")
	}
	// A clean-up needs a way to log in, like the check.
	y, _ := f.svc.Install(f.ctx, f.admin, f.linuxRequest(f.greenLinux(f.host, f.vm)))
	f.result(actionSSHStart, f.host, y.ID, false, nil, "install_failed")
	if _, err := f.svc.Cleanup(f.ctx, f.admin, CleanupInput{ID: y.ID, Account: Account{User: "hvtest"}, Confirm: "cleanup:web-01"}); code(err) != "validation_failed" {
		t.Errorf("a clean-up with no password or key: %v", err)
	}
}

func TestLinuxOptionsOfferBothGuests(t *testing.T) {
	f := newFix(t)
	o, err := f.svc.Options(f.ctx, f.admin, f.host, f.vm)
	if err != nil {
		t.Fatal(err)
	}
	if !o.Windows || !o.Linux {
		t.Errorf("%+v", o)
	}
}
