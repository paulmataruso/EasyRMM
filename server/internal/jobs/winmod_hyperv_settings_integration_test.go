//go:build integration

package jobs

import (
	"context"
	"crypto/rand"
	"encoding/json"
	"errors"
	"io"
	"log/slog"
	"strings"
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
	setVM     = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	setParams = `"vmId":"` + setVM + `","vmName":"hv-guest-1"`
	setRow    = `{"id":"` + setVM + `","name":"hv-guest-1","state":"off","generation":2,"version":"12.0","cpuCount":2,"cpuUsage":0,"memoryAssigned":0,"memoryDemand":0,"memoryStartup":1,"dynamicMemory":false,"uptimeSeconds":0,"heartbeat":"","replicationHealth":"","clustered":false,"incomplete":false,"busy":false,"biosSerial":"","macs":[]}`
)

func settingsFixture(t *testing.T) *fixture {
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
	hv := hvsvc.New(f.db, f.svc.audit, cat, func(context.Context, access.Caller, uuid.UUID, string, json.RawMessage) error { return nil }, log)
	f.svc.SetOperationGate(hv.Gate())
	return f
}

// The settings' actions through the real winmod path (ADR-0099, WP-SET): who may change settings, the typed VM name of tier 2 and 3,
// the step-up of tier 3, and a request that Hyper-V would refuse is refused before a job exists.
func TestWinmodHyperVSettingsTiers(t *testing.T) {
	f := settingsFixture(t)
	tech := f.user("tech@example.com", rbac.Assignment{Role: rbac.RoleTechnician, OrganizationID: f.acme, SiteID: f.hq})
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	jobs := func() int { return f.count(`SELECT count(*) FROM jobs`) }
	run := func(c access.Caller, action, p, confirm string) error {
		_, err := f.svc.RunWinmod(f.ctx, c, WinmodInput{DeviceID: dev, Action: action, Params: json.RawMessage(p), Confirm: confirm})
		return err
	}
	tier2 := map[string]string{
		"hyperv.vm_set_general":     `{` + setParams + `,"notes":"web"}`,
		"hyperv.vm_set_processor":   `{` + setParams + `,"count":4}`,
		"hyperv.vm_set_memory":      `{` + setParams + `,"startupMb":2048}`,
		"hyperv.vm_set_firmware":    `{` + setParams + `,"secureBoot":false}`,
		"hyperv.vm_tpm_enable":      `{` + setParams + `}`,
		"hyperv.vm_integration_set": `{` + setParams + `,"serviceId":"2497f4de-e9fa-4204-80e4-4b75c46419c0","enabled":false}`,
	}
	tier3 := map[string]string{
		"hyperv.vm_tpm_disable":     `{` + setParams + `}`,
		"hyperv.vm_upgrade_version": `{` + setParams + `}`,
	}
	const metering = `{` + setParams + `,"mode":"enable"}`

	// A Technician holds hyperv.operate, not hyperv.manage or hyperv.destroy: none of the nine is theirs.
	before := jobs()
	for a, p := range tier2 {
		fieldErr(t, run(tech, a, p, a+":hv-guest-1"), "deviceIds", "cannot")
	}
	for a, p := range tier3 {
		fieldErr(t, run(tech, a, p, a+":hv-guest-1"), "deviceIds", "cannot")
	}
	fieldErr(t, run(tech, "hyperv.vm_metering_set", metering, ""), "deviceIds", "cannot")
	if jobs() != before {
		t.Error("a refused request left a job")
	}

	// Tier 2: the VM's name is typed ("<action>:<vmName>"), not the computer's and not another VM's.
	for a, p := range tier2 {
		for _, c := range []string{"", a, a + ":HV-HOST", a + ":other"} {
			fieldErr(t, run(siteAdmin, a, p, c), "confirm", a+":hv-guest-1")
		}
		if err := run(siteAdmin, a, p, a+":hv-guest-1"); err != nil {
			t.Errorf("%s with the VM's name: %v", a, err)
		}
	}

	// Tier 1: no confirmation.
	if err := run(siteAdmin, "hyperv.vm_metering_set", metering, ""); err != nil {
		t.Errorf("metering: %v", err)
	}

	// Tier 3: the name typed and a step-up; nothing is queued without either.
	for a, p := range tier3 {
		fieldErr(t, run(siteAdmin, a, p, a+":other"), "confirm", a+":hv-guest-1")
		before = jobs()
		stepUpRequired := errors.New("step up required")
		f.svc.SetStepUp(stepUpStub{err: stepUpRequired})
		if err := run(siteAdmin, a, p, a+":hv-guest-1"); !errors.Is(err, stepUpRequired) {
			t.Errorf("%s without a fresh step-up: %v", a, err)
		}
		if jobs() != before {
			t.Errorf("%s left a job without a step-up", a)
		}
		f.svc.SetStepUp(stepUpStub{})
		if err := run(siteAdmin, a, p, a+":hv-guest-1"); err != nil {
			t.Errorf("%s with a step-up: %v", a, err)
		}
	}

	// A request Hyper-V would refuse, or that names no VM by its ID, is refused before a job exists.
	before = jobs()
	for a, p := range map[string]string{
		"hyperv.vm_set_memory":      `{` + setParams + `,"startupMb":1025}`,
		"hyperv.vm_set_general":     `{` + setParams + `}`,
		"hyperv.vm_set_processor":   `{"vmId":"*","vmName":"x","count":2}`,
		"hyperv.vm_integration_set": `{` + setParams + `,"serviceId":"Heartbeat","enabled":true}`,
		"hyperv.vm_metering_set":    `{` + setParams + `,"mode":"later"}`,
	} {
		if err := run(siteAdmin, a, p, a+":hv-guest-1"); err == nil {
			t.Errorf("%s took %s", a, p)
		}
	}
	if jobs() != before {
		t.Error("a refused request left a job")
	}
}

// A routine change waits 5 minutes for its computer, a tier 3 change 2 minutes.
func TestWinmodHyperVSettingsWaits(t *testing.T) {
	f := settingsFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	within := func(name string, got time.Time, want time.Duration) {
		t.Helper()
		if d := time.Until(got) - want; d > 10*time.Second || d < -10*time.Second {
			t.Errorf("%s: expires in %v, want about %v", name, time.Until(got), want)
		}
	}
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_set_processor", Params: json.RawMessage(`{` + setParams + `,"count":2}`), Confirm: "hyperv.vm_set_processor:hv-guest-1"})
	if err != nil {
		t.Fatal(err)
	}
	within("processor", r.ExpiresAt, 5*time.Minute)
	r, err = f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_upgrade_version", Params: json.RawMessage(`{` + setParams + `}`), Confirm: "hyperv.vm_upgrade_version:hv-guest-1"})
	if err != nil {
		t.Fatal(err)
	}
	within("upgrade", r.ExpiresAt, 2*time.Minute)
}

// A rename is refused while an operation is open on the VM or on the whole host, which know it by name; another general change is not,
// nor is a rename once the operation has settled or while it is another VM's. The audit of the request holds the new name.
func TestWinmodHyperVRenameOpenOperation(t *testing.T) {
	f := settingsFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	run := func(change string) error {
		_, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_set_general", Params: json.RawMessage(`{` + setParams + `,` + change + `}`), Confirm: "hyperv.vm_set_general:hv-guest-1"})
		return err
	}
	open := func(kind, vm string) {
		f.exec(`DELETE FROM hyperv_operations`)
		f.exec(`INSERT INTO hyperv_operations (id, organization_id, site_id, device_id, kind, action, vm_id, state, host_name) VALUES ($1, $2, $3, $4, $5, 'hyperv.t_op', $6, 'running', 'HV-HOST')`,
			uuid.New(), f.acme, f.hq, dev, kind, vm)
	}
	for _, c := range []struct{ kind, vm string }{{"write", setVM}, {"host_write", ""}} {
		open(c.kind, c.vm)
		before := f.count(`SELECT count(*) FROM jobs`)
		if e, ok := apperr.As(run(`"newName":"web-2"`)); !ok || e.Code != "vm_operation_open" {
			t.Errorf("a rename with an open %s operation: %v", c.kind, e)
		}
		if f.count(`SELECT count(*) FROM jobs`) != before {
			t.Error("a refused rename left a job")
		}
	}
	if err := run(`"notes":"web"`); err != nil {
		t.Errorf("notes with an open operation: %v", err)
	}
	open("write", uuid.NewString())
	if err := run(`"newName":"web-2"`); err != nil {
		t.Errorf("a rename with another VM's operation open: %v", err)
	}
	open("write", setVM)
	f.exec(`UPDATE hyperv_operations SET settled_at = now(), state = 'succeeded'`)
	if err := run(`"newName":"web-3"`); err != nil {
		t.Errorf("a rename after the operation settled: %v", err)
	}
	if n := f.count(`SELECT count(*) FROM audit_log WHERE action = 'winmod.hyperv.vm_set_general' AND details::text LIKE '%web-3%'`); n == 0 {
		t.Error("the audit does not hold the new name")
	}
}

// A request for a clustered VM is refused with 409 before a job exists, from the inventory the server last read; an old inventory is
// not a refusal (the script checks again on the computer).
func TestWinmodHyperVSettingsClusteredGuard(t *testing.T) {
	f := settingsFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	keep := func(taken time.Time) {
		f.exec(`DELETE FROM windows_module_snapshots`)
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'hyperv', 'hyperv.inventory', '', $2, false, $3)`, dev, taken,
			`{"total":1,"truncated":false,"vms":[{"id":"`+setVM+`","name":"hv-guest-1","state":"off","clustered":true,"serial":"","guid":"","macs":[]}]}`)
	}
	start := func() error {
		_, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_metering_set", Params: json.RawMessage(`{` + setParams + `,"mode":"enable"}`)})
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

// A change drops the VM list, the VM and the tasks, and keeps the inventory and the status.
func TestWinmodHyperVSettingsDropsVMOnly(t *testing.T) {
	f := settingsFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	for _, a := range []string{"hyperv.status", "hyperv.inventory", "hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"} {
		f.exec(`INSERT INTO windows_module_snapshots (device_id, module, action, params_hash, taken_at, sensitive, data)
			VALUES ($1, 'hyperv', $2, '', now(), false, '{}')`, dev, a)
	}
	have := func(action string) bool {
		return f.count(`SELECT count(*) FROM windows_module_snapshots WHERE device_id = $1 AND action = $2`, dev, action) == 1
	}
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_metering_set", Params: json.RawMessage(`{` + setParams + `,"mode":"reset"}`)})
	if err != nil {
		t.Fatal(err)
	}
	if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	out := winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"done":true,"jobId":"","row":` + setRow + `,"old":"{\"metering\":true}","new":"{\"metering\":true,\"reset\":true}"},"error":null}` + "\n"
	if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: out}); err != nil {
		t.Fatal(err)
	}
	for _, kept := range []string{"hyperv.status", "hyperv.inventory"} {
		if !have(kept) {
			t.Errorf("%s was dropped by a settings change", kept)
		}
	}
	for _, dropped := range []string{"hyperv.vm_list", "hyperv.vm_get", "hyperv.tasks"} {
		if have(dropped) {
			t.Errorf("%s was kept after a settings change", dropped)
		}
	}
}

// The audit holds the request (its parameters) and the result's old and new values as text, so a change can be put back by hand.
func TestWinmodHyperVSettingsAuditHoldsOldAndNew(t *testing.T) {
	f := settingsFixture(t)
	siteAdmin := f.user("sa@example.com", rbac.Assignment{Role: rbac.RoleSiteAdmin, OrganizationID: f.acme, SiteID: f.hq})
	dev := f.winmodDevice("HV-HOST", "windows")
	r, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_set_memory", Params: json.RawMessage(`{` + setParams + `,"startupMb":2048}`), Confirm: "hyperv.vm_set_memory:hv-guest-1"})
	if err != nil {
		t.Fatal(err)
	}
	if n := f.records("winmod.hyperv.vm_set_memory", "success", "sa@example.com"); n != 1 {
		t.Errorf("%d request rows", n)
	}
	if got := f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.vm_set_memory'`); !strings.Contains(got, `"startupMb": 2048`) {
		t.Errorf("the request row does not hold the parameters: %s", got)
	}
	if st, err := f.svc.Start(f.ctx, dev, r.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	out := winmod.ResultPrefix + `{"ok":true,"version":1,"data":{"done":true,"jobId":"","row":` + setRow + `,"old":"{\"startupMb\":1024}","new":"{\"startupMb\":2048}"},"error":null}` + "\n"
	if err := f.svc.Result(f.ctx, dev, r.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: out}); err != nil {
		t.Fatal(err)
	}
	got := f.str(`SELECT details::text FROM audit_log WHERE action = 'winmod.hyperv.vm_set_memory.result'`)
	for _, want := range []string{`"ok": true`, `"old": "{\"startupMb\":1024}"`, `"new": "{\"startupMb\":2048}"`} {
		if !strings.Contains(got, want) {
			t.Errorf("the result row lacks %s: %s", want, got)
		}
	}
	// A refusal of the computer is audited as a refusal, with its code.
	r2, err := f.svc.RunWinmod(f.ctx, siteAdmin, WinmodInput{DeviceID: dev, Action: "hyperv.vm_set_processor", Params: json.RawMessage(`{` + setParams + `,"count":4}`), Confirm: "hyperv.vm_set_processor:hv-guest-1"})
	if err != nil {
		t.Fatal(err)
	}
	if st, err := f.svc.Start(f.ctx, dev, r2.RunID); err != nil || !st.Proceed {
		t.Fatal(st, err)
	}
	refused := winmod.ResultPrefix + `{"ok":false,"version":1,"data":null,"error":{"code":"vm_must_be_off","message":"Turn the virtual machine off first."}}` + "\n"
	if err := f.svc.Result(f.ctx, dev, r2.RunID, agentproto.ResultRequest{Status: StatusSucceeded, ExitCode: ptr(0), Stdout: refused}); err != nil {
		t.Fatal(err)
	}
	res, err := f.svc.ReadWinmodResult(f.ctx, siteAdmin, r2.RunID)
	if err != nil || res.OK == nil || *res.OK || !strings.Contains(string(res.Failure), "vm_must_be_off") {
		t.Errorf("the refusal: %+v, %v", res, err)
	}
}
