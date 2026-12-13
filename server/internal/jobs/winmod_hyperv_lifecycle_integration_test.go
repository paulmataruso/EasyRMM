//go:build integration

package jobs

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/access"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/audit"
	hvsvc "github.com/paulmataruso/easyrmm/server/internal/hyperv"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/secrets"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv"
)

const (
	lcVM   = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	lcDone = winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"done":true,"jobId":"","row":null},"error":null}` + "\n"
)

func lifecycleFixture(t *testing.T) *fixture {
	t.Helper()
	f := newFixture(t)
	cat, err := winmod.NewCatalog(hyperv.Actions()...)
	if err != nil {
		t.Fatal(err)
	}
	raw := make([]byte, 32)
	_, _ = rand.Read(raw)
	sealer, err := secrets.NewSealer(secrets.Key{ID: "k1", Raw: raw})
	if err != nil {
		t.Fatal(err)
	}
	log := slog.New(slog.NewTextHandler(io.Discard, nil))
	f.svc.SetWinmod(cat, modules.New(f.db, audit.New(f.db, time.Now), log), sealer)
	f.svc.SetStepUp(stepUpStub{})
	// vm_delete is Registered (it receives the registered VM IDs), so it runs only with the failure-safety gate, as in the application.
	hv := hvsvc.New(f.db, f.svc.audit, cat, func(context.Context, access.Caller, uuid.UUID, string, json.RawMessage) error { return nil }, log)
	f.svc.SetOperationGate(hv.Gate())
	return f
}

// The lifecycle's actions through the real winmod path (ADR-0099): the tiers and the typed VM name, the step-up of tier 3,
// who may turn off and who may delete, and the clustered guard before a job exists.
func TestWinmodHyperVLifecycleTiers(t *testing.T) {
	f := lifecycleFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	jobs := func() int { return f.count(`SELECT count(*) FROM jobs`) }
	const params = `{"vmId":"` + lcVM + `","vmName":"hv-guest-1"}`
	run := func(c access.Caller, action, p, confirm string) error {
		_, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
		return err
	}

	// Tier 1: no confirmation. A Technician runs it.
	for _, a := range []string{"vm_start", "vm_save", "vm_pause", "vm_resume"} {
		if err := run(tech, "hyperv."+a, params, ""); err != nil {
			t.Errorf("a Technician runs %s: %v", a, err)
		}
	}
	// A VM that is named by anything but its ID is refused before a job exists.
	before := jobs()
	for _, bad := range []string{`{"vmId":"hv-guest-1","vmName":"hv-guest-1"}`, `{"vmId":"*","vmName":"x"}`, `{"vmId":"` + lcVM + `"}`} {
		if run(tech, "hyperv.vm_start", bad, "") == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
	if jobs() != before {
		t.Error("a refused request left a job")
	}

	// Tier 2: the VM's name is typed ("<action>:<vmName>"), not the computer's.
	for _, a := range []string{"vm_shutdown", "vm_restart"} {
		name := "hyperv." + a
		for _, c := range []string{"", name, name + ":HV-HOST", name + ":other"} {
			fieldErr(t, run(tech, name, params, c), "confirm", name+":hv-guest-1")
		}
		if err := run(tech, name, params, name+":hv-guest-1"); err != nil {
			t.Errorf("%s with the VM's name: %v", a, err)
		}
	}

	// Tier 3: a Technician may turn off and reset, with the name typed and a step-up; nothing is queued without either.
	for _, a := range []string{"vm_turn_off", "vm_reset"} {
		name := "hyperv." + a
		fieldErr(t, run(tech, name, params, name+":other"), "confirm", name+":hv-guest-1")
		before = jobs()
		stepUpRequired := errors.New("step up required")
		f.svc.SetStepUp(stepUpStub{err: stepUpRequired})
		if err := run(tech, name, params, name+":hv-guest-1"); !errors.Is(err, stepUpRequired) {
			t.Errorf("%s without a fresh step-up: %v", a, err)
		}
		if jobs() != before {
			t.Errorf("%s left a job without a step-up", a)
		}
		f.svc.SetStepUp(stepUpStub{})
		if err := run(tech, name, params, name+":hv-guest-1"); err != nil {
			t.Errorf("a Technician runs %s with a step-up: %v", a, err)
		}
	}

	// A Technician cannot delete; a Site Administrator can, with the name typed and the step-up. deleteFiles is a boolean.
	const del = "hyperv.vm_delete"
	fieldErr(t, run(tech, del, params, del+":hv-guest-1"), "deviceIds", "cannot")
	fieldErr(t, run(siteAdmin, del, params, ""), "confirm", del+":hv-guest-1")
	if run(siteAdmin, del, `{"vmId":"`+lcVM+`","vmName":"hv-guest-1","deleteFiles":"yes"}`, del+":hv-guest-1") == nil {
		t.Error("deleteFiles took text")
	}
	before = jobs()
	if err := run(siteAdmin, del, `{"vmId":"`+lcVM+`","vmName":"hv-guest-1","deleteFiles":true}`, del+":hv-guest-1"); err != nil {
		t.Errorf("a Site Administrator deletes: %v", err)
	}
	if jobs() != before+1 {
		t.Error("the delete did not make one job")
	}
}

// A request for a clustered VM is refused with 409 before a job exists, from the inventory the server last read; an old
// inventory is not a refusal (the script checks again on the computer).
func TestWinmodHyperVLifecycleClusteredGuard(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	keep := func(taken time.Time) {
		f.exec(`DELETE FROM windows_module_snapshots`)
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'hyperv', 'hyperv.inventory', '', $2, false, $3)`, dev, taken,
			`{"total":1,"truncated":false,"vms":[{"id":"`+lcVM+`","name":"hv-guest-1","state":"running","clustered":true,"serial":"","guid":"","macs":[]}]}`)
	}
	const params = `{"vmId":"` + lcVM + `","vmName":"hv-guest-1"}`
	start := func() error {
		_, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_pause", Params: json.RawMessage(params)})
		return err
	}
	before := f.count(`SELECT count(*) FROM jobs`)
	keep(time.Now())
	if e, ok := apperr.As(start()); !ok || e.Code != "clustered_vm" || e.Kind != apperr.KindConflict {
		t.Fatalf("a clustered VM: %v", e)
	}
	if f.count(`SELECT count(*) FROM jobs`) != before {
		t.Error("a refused change left a job")
	}
	keep(time.Now().Add(-3 * time.Hour))
	if err := start(); err != nil {
		t.Errorf("an old inventory refused a change: %v", err)
	}
}

// A routine change waits 5 minutes for its computer, a tier 3 change 2 minutes.
func TestWinmodHyperVLifecycleWaits(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	within := func(name string, got time.Time, want time.Duration) {
		t.Helper()
		if d := time.Until(got) - want; d > 10*time.Second || d < -10*time.Second {
			t.Errorf("%s: expires in %v, want about %v", name, time.Until(got), want)
		}
	}
	const params = `{"vmId":"` + lcVM + `","vmName":"hv-guest-1"}`
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_start", Params: json.RawMessage(params)})
	if err != nil {
		t.Fatal(err)
	}
	within("start", r.ExpiresAt, 5*time.Minute)
	r, err = f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_turn_off", Params: json.RawMessage(params), Confirm: "hyperv.vm_turn_off:hv-guest-1"})
	if err != nil {
		t.Fatal(err)
	}
	within("turn off", r.ExpiresAt, 2*time.Minute)
}

// A change drops the VM list, the VM and the tasks, and keeps the inventory and the status: the cluster guard and the alerts
// read them.
func TestWinmodHyperVLifecycleDropsVMOnly(t *testing.T) {
	f := lifecycleFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	for _, a := range []string{"hyperv.status", "hyperv.inventory", "hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"} {
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'hyperv', $2, '', now(), false, '{}')`, dev, a)
	}
	have := func(action string) bool {
		return f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, dev, action) == 1
	}
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_save", Params: json.RawMessage(`{"vmId":"` + lcVM + `","vmName":"hv-guest-1"}`)})
	if err != nil {
		t.Fatal(err)
	}
	if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: lcDone}); err != nil {
		t.Fatal(err)
	}
	for _, kept := range []string{"hyperv.status", "hyperv.inventory"} {
		if !have(kept) {
			t.Errorf("%s was dropped by a lifecycle change", kept)
		}
	}
	for _, dropped := range []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"} {
		if have(dropped) {
			t.Errorf("%s was kept after a lifecycle change", dropped)
		}
	}
}
