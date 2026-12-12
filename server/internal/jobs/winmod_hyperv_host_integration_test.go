//go:build integration

package jobs

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

// WP-H's actions through the real winmod path (ADR-0099): who may change the host, the computer's name typed (not a step-up), the
// audit rows with old and new, and what each action drops from the stored reads.

const (
	hostSetDone = winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"done":true,"old":"{\"vmPath\":\"C:\\\\a\",\"numaSpanning\":true}","new":"{\"vmPath\":\"D:\\\\b\",\"numaSpanning\":false}","restartNeeded":true},"error":null}` + "\n"
	restartDone = winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"done":true,"old":"{\"service\":\"running\"}","new":"{\"service\":\"running\"}"},"error":null}` + "\n"
)

func TestWinmodHyperVHostTiersAndWho(t *testing.T) {
	f := lifecycleFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	jobs := func() int { return f.count(`SELECT count(*) FROM jobs`) }
	run := func(c access.Caller, action, p, confirm string) error {
		_, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
		return err
	}
	const set = `{"device":"HV-HOST","vmPath":"D:\\VMs","numaSpanning":false}`
	const restart = `{"device":"HV-HOST"}`

	// A Technician holds hyperv.operate, not hyperv.manage: neither action is theirs, even with the name typed.
	before := jobs()
	fieldErr(t, run(tech, "hyperv.host_set", set, "hyperv.host_set:HV-HOST"), "deviceIds", "cannot")
	fieldErr(t, run(tech, "hyperv.service_restart", restart, "hyperv.service_restart:HV-HOST"), "deviceIds", "cannot")
	if jobs() != before {
		t.Error("a refused request left a job")
	}
	// The Technician reads the health, which needs only hyperv.view.
	if err := run(tech, "hyperv.health", `{}`, ""); err != nil {
		t.Errorf("a Technician reads the health: %v", err)
	}

	// Tier 2: the computer's name, "<action>:<name>"; the VM-name form, nothing and another computer are refused.
	for _, a := range []struct{ action, params string }{{"hyperv.host_set", set}, {"hyperv.service_restart", restart}} {
		for _, c := range []string{"", a.action, a.action + ":other", a.action + ":vm-1"} {
			fieldErr(t, run(siteAdmin, a.action, a.params, c), "confirm", a.action+":HV-HOST")
		}
		// The device parameter that names another computer is not the computer's name either.
		other := strings.Replace(a.params, "HV-HOST", "OTHER-HOST", 1)
		fieldErr(t, run(siteAdmin, a.action, other, a.action+":OTHER-HOST"), "confirm", "not the computer's name")
	}
	if jobs() != before+1 { // only the health read made a job
		t.Errorf("%d jobs, want %d", jobs(), before+1)
	}

	// No step-up is asked for: the stub that refuses every step-up lets a tier 2 change through.
	f.svc.SetStepUp(stepUpStub{err: errStepUp})
	for _, a := range []struct{ action, params string }{{"hyperv.host_set", set}, {"hyperv.service_restart", restart}} {
		lower := strings.Replace(a.params, "HV-HOST", "hv-host", 1)
		if err := run(siteAdmin, a.action, lower, a.action+":hv-host"); err != nil { // the name is compared ignoring case
			t.Errorf("%s with the name typed: %v", a.action, err)
		}
	}

	// Parameters: the request names nothing a script cannot take.
	for _, bad := range []string{`{"device":"HV-HOST","vmPath":"..\\x"}`, `{"device":"HV-HOST","numaSpanning":"yes"}`, `{"device":"HV-HOST","migration":true}`, `{"vmPath":"D:\\VMs"}`} {
		if run(siteAdmin, "hyperv.host_set", bad, "hyperv.host_set:HV-HOST") == nil {
			t.Errorf("host_set took %s", bad)
		}
	}
}

var errStepUp = errors.New("step up required")

// A change that ends writes the audit row of its result, with old and new as text, after the row made with the job.
func TestWinmodHyperVHostAudit(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	finish := func(action, params, out string) {
		t.Helper()
		r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(params), Confirm: action + ":HV-HOST"})
		if err != nil {
			t.Fatal(err)
		}
		if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
			t.Fatal(st, err)
		}
		if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: out}); err != nil {
			t.Fatal(err)
		}
	}
	finish("hyperv.host_set", `{"device":"HV-HOST","vmPath":"D:\\b","numaSpanning":false}`, hostSetDone)
	finish("hyperv.service_restart", `{"device":"HV-HOST"}`, restartDone)

	for _, a := range []string{"host_set", "service_restart"} {
		if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, "winmod.hyperv."+a); n != 1 {
			t.Errorf("%s: %d rows when the job was made", a, n)
		}
		if n := f.count(`SELECT count(*) FROM audit_log WHERE action = $1`, "winmod.hyperv."+a+".result"); n != 1 {
			t.Errorf("%s: %d result rows", a, n)
		}
	}
	got := f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.host_set.result'`)
	for _, want := range []string{"old", "new", "numaSpanning", "D:"} {
		if !strings.Contains(got, want) {
			t.Errorf("the host_set result row lacks %q: %s", want, got)
		}
	}
	got = f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.service_restart.result'`)
	if !strings.Contains(got, "running") {
		t.Errorf("the restart result row: %s", got)
	}
	// What the request row carries is the parameters and never anything else about the host.
	got = f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.host_set'`)
	if !strings.Contains(got, "vmPath") {
		t.Errorf("the request row: %s", got)
	}
}

// host_set drops the host's status and keeps the inventory (the cluster guard and the alerts read it) and the health; the restart
// names no drops, so every Hyper-V read of the computer goes.
func TestWinmodHyperVHostDrops(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	seed := func() {
		f.exec(`DELETE FROM windows_module_snapshots`)
		for _, a := range []string{"hyperv.status", "hyperv.inventory", "hyperv.health", "hyperv.vm_list", "hyperv.tasks"} {
			f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
				VALUES ($1, 'hyperv', $2, '', now(), false, '{}')`, dev, a)
		}
	}
	have := func(action string) bool {
		return f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, dev, action) == 1
	}
	finish := func(action, params, out string) {
		t.Helper()
		r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(params), Confirm: action + ":HV-HOST"})
		if err != nil {
			t.Fatal(err)
		}
		if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
			t.Fatal(st, err)
		}
		if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: out}); err != nil {
			t.Fatal(err)
		}
	}
	seed()
	finish("hyperv.host_set", `{"device":"HV-HOST","enhancedSession":true}`, hostSetDone)
	for _, kept := range []string{"hyperv.inventory", "hyperv.health", "hyperv.vm_list", "hyperv.tasks"} {
		if !have(kept) {
			t.Errorf("host_set dropped %s", kept)
		}
	}
	if have("hyperv.status") {
		t.Error("host_set kept the status it changed")
	}
	seed()
	finish("hyperv.service_restart", `{"device":"HV-HOST"}`, restartDone)
	for _, dropped := range []string{"hyperv.status", "hyperv.inventory", "hyperv.health", "hyperv.vm_list", "hyperv.tasks"} {
		if have(dropped) {
			t.Errorf("the restart kept %s", dropped)
		}
	}
}

// A change waits 5 minutes for its computer.
func TestWinmodHyperVHostWaits(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.service_restart", Params: json.RawMessage(`{"device":"HV-HOST"}`), Confirm: "hyperv.service_restart:HV-HOST"})
	if err != nil {
		t.Fatal(err)
	}
	if d := time.Until(r.ExpiresAt) - 5*time.Minute; d > 10*time.Second || d < -10*time.Second {
		t.Errorf("expires in %v, want about 5m", time.Until(r.ExpiresAt))
	}
}
