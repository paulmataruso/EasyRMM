//go:build integration

package jobs

import (
	"encoding/json"
	"errors"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

const (
	ckVM = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	ckCP = "5c1d9f0e-0b6a-4a1c-8f55-0e6a1c3f2d10"
)

// The checkpoint actions through the real winmod path (ADR-0099, WP-CK): who may run which, the typed checkpoint name of apply and delete,
// the step-up of tier 3, the opId every operation needs, and the audit rows.
func TestWinmodHyperVCheckpoints(t *testing.T) {
	f := lifecycleFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	ro := f.user("ro@example.com", rbac.Assignment{Role: rbac.RoleReadOnly, OrganizationID: f.acme, SiteID: f.hq})
	dev := ckHost(t, f)
	jobs := func() int { return f.count(`SELECT count(*) FROM jobs`) }
	run := func(c access.Caller, action, p, confirm string) (*WinmodRun, error) {
		r, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
		return r, err
	}
	vm := `"vmId":"` + ckVM + `","vmName":"web 1"`
	op := func() string { return `"opId":"` + uuid.NewString() + `"` }

	// The list is a read: view is enough, Read-Only holds none.
	fieldErr(t, ckErr(run(ro, "hyperv.checkpoint_list", `{"vmId":"`+ckVM+`"}`, "")), "deviceIds", "cannot")
	if _, err := run(tech, "hyperv.checkpoint_list", `{"vmId":"`+ckVM+`"}`, ""); err != nil {
		t.Errorf("a Technician lists: %v", err)
	}

	// Create and rename are operate: a Technician runs them. Create takes an opId; a name with a colon is refused before a job exists.
	before := jobs()
	if _, err := run(tech, "hyperv.checkpoint_create", `{`+vm+`,"name":"EasyRMM 2026-12-12 10-30",`+op()+`}`, ""); err != nil {
		t.Errorf("a Technician creates: %v", err)
	}
	if _, err := run(tech, "hyperv.checkpoint_rename", `{`+vm+`,"checkpointId":"`+ckCP+`","newName":"before the upgrade"}`, ""); err != nil {
		t.Errorf("a Technician renames: %v", err)
	}
	after := jobs()
	for _, bad := range []string{`{` + vm + `,"name":"a:b",` + op() + `}`, `{` + vm + `}`, `{"vmId":"web 1","vmName":"web 1",` + op() + `}`} {
		if _, err := run(tech, "hyperv.checkpoint_create", bad, ""); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	if jobs() != after || after != before+2 {
		t.Errorf("jobs %d, %d, %d: a refused request left a job", before, after, jobs())
	}

	// One operation is open per VM: the create above is ended here so the next one can start.
	closeAll := func() { f.exec(`DELETE FROM hyperv_operations`) }
	closeAll()

	// Apply and delete are destroy, tier 3: a Technician may not; a Site Administrator needs the checkpoint's name typed and a step-up.
	for _, a := range []string{"checkpoint_apply", "checkpoint_delete"} {
		name := "hyperv." + a
		p := func() string {
			return `{` + vm + `,"checkpointId":"` + ckCP + `","checkpointName":"before the upgrade",` + op() + `}`
		}
		_, err := run(tech, name, p(), name+":before the upgrade")
		fieldErr(t, err, "deviceIds", "cannot")
		for _, c := range []string{"", name, name + ":web 1", name + ":other"} {
			_, err := run(siteAdmin, name, p(), c)
			fieldErr(t, err, "confirm", name+":before the upgrade")
		}
		before = jobs()
		stepUpRequired := errors.New("step up required")
		f.svc.SetStepUp(stepUpStub{err: stepUpRequired})
		if _, err := run(siteAdmin, name, p(), name+":before the upgrade"); !errors.Is(err, stepUpRequired) {
			t.Errorf("%s without a step-up: %v", a, err)
		}
		if jobs() != before {
			t.Errorf("%s left a job without a step-up", a)
		}
		f.svc.SetStepUp(stepUpStub{})
		if _, err := run(siteAdmin, name, p(), name+":before the upgrade"); err != nil {
			t.Errorf("a Site Administrator runs %s: %v", a, err)
		}
		closeAll()
	}
	// A request that carries the server's own parameters is refused.
	if _, err := run(siteAdmin, "hyperv.checkpoint_create", `{`+vm+`,`+op()+`,"_hold":{}}`, ""); err == nil {
		t.Error("a client sent _hold")
	}
}

func ckErr(_ *WinmodRun, err error) error { return err }

// The same opId a second time is refused (the operation exists), the audit has the request and, once the result is in, the result with the
// operation's ID, and a change's start result drops the checkpoint list, the VM and the tasks.
func TestWinmodHyperVCheckpointCreateAuditAndDrops(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := ckHost(t, f)
	for _, a := range []string{"hyperv.checkpoint_list", "hyperv.vm_get", "hyperv.vm_list", "hyperv.tasks", "hyperv.inventory"} {
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'hyperv', $2, '', now(), false, '{}')`, dev, a)
	}
	opID := uuid.NewString()
	params := `{"vmId":"` + ckVM + `","vmName":"web 1","opId":"` + opID + `"}`
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.checkpoint_create", Params: json.RawMessage(params)})
	if err != nil {
		t.Fatal(err)
	}
	if _, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.checkpoint_create", Params: json.RawMessage(params)}); err == nil {
		t.Error("the same opId started a second operation")
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.hyperv.checkpoint_create'`); n != 1 {
		t.Errorf("%d request audit rows", n)
	}
	if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	line := `{"ok":true,"version":1,"data":{"opId":"` + opID + `","jobId":null,"state":"starting","revision":1,"epoch":1,"alreadyStarted":false,"lowSpace":true},"error":null}` + "\n"
	if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: winmod.ResultPrefix + line}); err != nil {
		t.Fatal(err)
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.checkpoint_create.result'`); got == "" || !strings.Contains(got, opID) {
		t.Errorf("the result audit row: %q", got)
	}
	have := func(action string) bool {
		return f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, dev, action) == 1
	}
	if !have("hyperv.inventory") {
		t.Error("the inventory was dropped")
	}
	for _, dropped := range []string{"hyperv.checkpoint_list", "hyperv.vm_get", "hyperv.vm_list", "hyperv.tasks"} {
		if have(dropped) {
			t.Errorf("%s was kept after a checkpoint change", dropped)
		}
	}
}

// ckHost is a Hyper-V host the operation gate accepts: online, with an agent that carries the host side of the failure safety, which has said
// what it accepts (a new build must).
func ckHost(t *testing.T, f *fixture) uuid.UUID {
	t.Helper()
	dev := f.winmodDevice("HV-HOST", "windows")
	f.exec(`UPDATE devices SET agent_version = '1.0.0-rc.99', agent_last_seen_at = now() WHERE id = $1`, dev)
	if _, err := f.svc.Poll(f.ctx, dev, []string{agentproto.CapJobPwsh, agentproto.CapJobParams}); err != nil {
		t.Fatal(err)
	}
	return dev
}
