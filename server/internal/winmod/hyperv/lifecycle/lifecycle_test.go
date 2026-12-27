package lifecycle

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/checkpoints"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/storage"
)

const vmID = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"

// The lifecycle catalog needs the foundation's: its drops name the foundation's reads.
func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(append(append(append(core.Actions(), storage.Actions()...), network.Actions()...), checkpoints.Actions()...), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// ADR-0099 section 4: tier, permission, timeout, wait and subject of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm            rbac.Permission
		timeout         int
		wait            time.Duration
		confirm, stepUp bool
	}
	const m = time.Minute
	want := map[string]row{
		"vm_start":    {rbac.PermHyperVOperate, 120, 5 * m, false, false},
		"vm_save":     {rbac.PermHyperVOperate, 120, 5 * m, false, false},
		"vm_pause":    {rbac.PermHyperVOperate, 60, 5 * m, false, false},
		"vm_resume":   {rbac.PermHyperVOperate, 120, 5 * m, false, false},
		"vm_shutdown": {rbac.PermHyperVOperate, 180, 5 * m, true, false},
		"vm_restart":  {rbac.PermHyperVOperate, 180, 5 * m, true, false},
		"vm_turn_off": {rbac.PermHyperVOperate, 120, 2 * m, true, true},
		"vm_reset":    {rbac.PermHyperVOperate, 120, 2 * m, true, true},
		"vm_delete":   {rbac.PermHyperVDestroy, 600, 2 * m, true, true},
		// The old copy of a failed-over VM (ADR-0115 section 6.2): tier 3 like a delete, and gated by the other host's read.
		"vm_remove_old_copy": {rbac.PermHyperVDestroy, 300, 2 * m, true, true},
	}
	c := catalog(t)
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.Wait != w.wait || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() != w.stepUp {
			t.Errorf("%s: %+v", name, a)
		}
		if w.confirm && a.Subject != "vmName" || !a.Changes || a.Quick || a.IsNative() || a.Guard == nil {
			t.Errorf("%s: subject %q changes=%v quick=%v native=%v guard=%v", name, a.Subject, a.Changes, a.Quick, a.IsNative(), a.Guard != nil)
		}
	}
	if len(Actions()) != len(want) {
		t.Errorf("%d actions, want %d", len(Actions()), len(want))
	}
}

// A change drops the list, the VM and the tasks, and never the inventory or the status (the cluster guard and the alerts
// read them).
func TestDropsVMOnly(t *testing.T) {
	for _, a := range Actions() {
		got := strings.Join(a.Invalidates, ",")
		want := "hyperv.vm_list,hyperv.vm_get,hyperv.tasks"
		switch a.Name {
		case "hyperv.vm_delete":
			want += ",hyperv.vhd_list,hyperv.switch_list,hyperv.checkpoint_list"
		case OldCopyAction:
			want += ",hyperv.vhd_list,hyperv.checkpoint_list"
		}
		if got != want {
			t.Errorf("%s drops %s", a.Name, got)
		}
		for _, n := range a.Invalidates {
			if n == "hyperv.inventory" || n == "hyperv.status" {
				t.Errorf("%s drops %s", a.Name, n)
			}
		}
	}
}

func TestPinsMatchScripts(t *testing.T) {
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil {
		t.Fatal(err)
	}
	if len(entries) != len(Actions()) || len(pins) != len(entries) {
		t.Errorf("%d scripts, %d actions, %d pins", len(entries), len(Actions()), len(pins))
	}
	for _, a := range Actions() {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", a.Name)
		}
		if strings.Contains(a.Script, "$env:") || strings.Contains(a.Script, "-ComputerName") || strings.Contains(a.Script, "-CimSession") {
			t.Errorf("%s reads the environment or reaches another computer", a.Name)
		}
	}
}

func TestParametersAndConfirmations(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"vm_start", "vm_shutdown", "vm_turn_off", "vm_delete"} {
		a, _ := c.Lookup("hyperv." + name)
		for _, bad := range []string{`{}`, `{"vmId":"hv-guest-1","vmName":"x"}`, `{"vmId":"*","vmName":"x"}`, `{"vmId":"` + vmID + `"}`, `{"vmId":"` + vmID + `","vmName":" x"}`} {
			if _, err := a.Validate(json.RawMessage(bad)); err == nil {
				t.Errorf("%s took %s", name, bad)
			}
		}
	}
	// The typed text is the VM's name, not the computer's: "hyperv.vm_turn_off:<vmName>".
	off, _ := c.Lookup("hyperv.vm_turn_off")
	ck, err := off.Validate(json.RawMessage(`{"vmId":"` + vmID + `","vmName":"hv-guest-1"}`))
	if err != nil || ck.Subject != "hv-guest-1" || off.ConfirmText(ck.Subject) != "hyperv.vm_turn_off:hv-guest-1" {
		t.Errorf("turn off: %v %+v", err, ck)
	}
	del, _ := c.Lookup("hyperv.vm_delete")
	if _, err := del.Validate(json.RawMessage(`{"vmId":"` + vmID + `","vmName":"a","deleteFiles":"yes"}`)); err == nil {
		t.Error("deleteFiles took text")
	}
	if _, err := del.Validate(json.RawMessage(`{"vmId":"` + vmID + `","vmName":"a","deleteFiles":true}`)); err != nil {
		t.Error(err)
	}
	start, _ := c.Lookup("hyperv.vm_start")
	if _, err := start.Validate(json.RawMessage(`{"vmId":"` + vmID + `","vmName":"a","deleteFiles":true}`)); err == nil {
		t.Error("start took a parameter it does not declare")
	}
}

// vm_delete deletes files, so the server must send it the registered VM IDs (contract section 4); no other lifecycle action does.
func TestOnlyDeleteReceivesRegisteredIDs(t *testing.T) {
	for _, a := range Actions() {
		if want := a.Name == "hyperv.vm_delete"; a.Registered != want {
			t.Errorf("%s: Registered = %v, want %v", a.Name, a.Registered, want)
		}
	}
}

// A request for a clustered VM is refused before a job exists, from the inventory the server last read.
func TestClusteredGuard(t *testing.T) {
	inv := func(clustered bool) winmod.SnapshotLookup {
		return func(action string, _ time.Duration) (json.RawMessage, bool) {
			if action != "hyperv.inventory" {
				return nil, false
			}
			b, _ := json.Marshal(map[string]any{"total": 1, "truncated": false, "vms": []map[string]any{{"id": strings.ToUpper(vmID), "name": "a", "state": "off", "clustered": clustered}}})
			return b, true
		}
	}
	for _, a := range Actions() {
		err := a.Guard(inv(true), map[string]any{"vmId": vmID})
		if e, ok := apperr.As(err); !ok || e.Code != "clustered_vm" {
			t.Errorf("%s: %v", a.Name, err)
		}
		if err := a.Guard(inv(false), map[string]any{"vmId": vmID}); err != nil {
			t.Errorf("%s refused a VM that is not clustered: %v", a.Name, err)
		}
		if err := a.Guard(func(string, time.Duration) (json.RawMessage, bool) { return nil, false }, map[string]any{"vmId": vmID}); err != nil {
			t.Errorf("%s refused without an inventory: %v", a.Name, err)
		}
	}
}

func TestResultsAreStrict(t *testing.T) {
	c := catalog(t)
	ok := map[string]string{
		"vm_start":    `{"done":true,"jobId":"","row":{"id":"` + vmID + `","name":"a","state":"running","generation":2,"version":"12.0","cpuCount":2,"cpuUsage":0,"memoryAssigned":0,"memoryDemand":0,"memoryStartup":1,"dynamicMemory":false,"uptimeSeconds":0,"heartbeat":"","replicationHealth":"","clustered":false,"incomplete":false,"busy":false,"biosSerial":"","macs":[]}}`,
		"vm_shutdown": `{"done":false,"jobId":"","row":{"id":"` + vmID + `","name":"a","state":"stopping","generation":2,"version":"12.0","cpuCount":2,"cpuUsage":0,"memoryAssigned":0,"memoryDemand":0,"memoryStartup":1,"dynamicMemory":false,"uptimeSeconds":0,"heartbeat":"","replicationHealth":"","clustered":false,"incomplete":false,"busy":false,"biosSerial":"","macs":[]}}`,
		"vm_delete":   `{"done":true,"deleted":["C:\\HyperV\\a\\a.vhdx"],"kept":[{"path":"C:\\HyperV\\base.vhdx","reason":"shared"}],"folderRemoved":true,"truncated":false}`,
	}
	for name, data := range ok {
		a, _ := c.Lookup("hyperv." + name)
		res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`)
		if err != nil || !res.OK {
			t.Errorf("%s: %v", name, err)
		}
		if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + strings.Replace(data, `"done"`, `"extra":1,"done"`, 1) + `,"error":null}`); err == nil {
			t.Errorf("%s took a field it does not declare", name)
		}
	}
}

func script(t *testing.T, name string) string {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a.Script
}

// A graceful shut down or restart checks the Shutdown service before it makes any call, never escalates to a turn off and
// never uses a cmdlet that would force one.
func TestShutdownChecksTheServiceFirst(t *testing.T) {
	lib := script(t, "vm_shutdown")
	check := strings.Index(lib, "function Invoke-GuestShutdown")
	if check < 0 {
		t.Fatal("no Invoke-GuestShutdown")
	}
	fn := lib[check:]
	if end := strings.Index(fn[1:], "\nfunction "); end > 0 {
		fn = fn[:end+1]
	}
	svc, call := strings.Index(fn, "Assert-ShutdownService $fn_Vm"), strings.Index(fn, "Invoke-CimMethod")
	if svc < 0 || call < 0 || svc > call {
		t.Errorf("the service check (%d) must come before the call (%d)", svc, call)
	}
	for _, name := range []string{"vm_shutdown", "vm_restart"} {
		s := script(t, name)
		for _, bad := range []string{"Stop-VM", "Restart-VM", "RequestStateChange", "Invoke-VmStateChange"} {
			body := s[strings.LastIndex(s, "try {"):]
			if strings.Contains(body, bad) {
				t.Errorf("%s calls %s", name, bad)
			}
		}
		if !strings.Contains(s, "'no_integration'") || !strings.Contains(s, "'Enabled'") || !strings.Contains(s, "'PrimaryOperationalStatus'") {
			t.Errorf("%s does not refuse a disabled or unhealthy Shutdown service", name)
		}
	}
	if !strings.Contains(script(t, "vm_restart"), "'InitiateReboot'") || !strings.Contains(script(t, "vm_restart"), "'not_supported'") {
		t.Error("restart does not use InitiateReboot or refuse its absence")
	}
	if !strings.Contains(script(t, "vm_shutdown"), "9f8233ac-be49-4c79-8ee3-e7e1985b2077") {
		t.Error("the Shutdown service is not found by its GUID")
	}
}

// Delete reads every disk chain and who uses it before the VM goes, never deletes an ISO, and only a VM that is off.
func TestDeleteReadsBeforeItRemoves(t *testing.T) {
	s := script(t, "vm_delete")
	fn := s[strings.Index(s, "function Remove-VmAndFiles"):]
	plan, remove := strings.Index(fn, "Get-DeletePlan $fn_Vm"), strings.Index(fn, "Hyper-V\\Remove-VM")
	if plan < 0 || remove < 0 || plan > remove {
		t.Errorf("the plan (%d) must be made before Remove-VM (%d)", plan, remove)
	}
	for _, want := range []string{"'vm_running'", "'replication_enabled'", "Assert-VmChangeable", "-LiteralPath", "avhdx", "'shared'"} {
		if !strings.Contains(s, want) {
			t.Errorf("vm_delete lacks %s", want)
		}
	}
	if strings.Contains(s, "'iso'") || strings.Contains(s, "Remove-Item -Path") || strings.Contains(s, "-Recurse") {
		t.Error("vm_delete could delete an ISO, a wildcard or a tree")
	}
	// The DVD drives are read for who uses a file, and a DVD never keeps a disk (its file is never in a chain).
	if !strings.Contains(s, "$fn_kind -eq 'dvd'") {
		t.Error("a DVD is not set aside when deciding who else uses a disk")
	}
}

// Removing a VM removes the checkpoint disks it owns (the real Hyper-V does, on the runner). A disk file that was there when the
// plan was made and is gone afterwards is reported as deleted, not as kept for being missing; one that was never there is kept.
func TestGoneAfterRemoveIsDeleted(t *testing.T) {
	s := script(t, "vm_delete")
	plan := s[strings.Index(s, "function Get-DeletePlan"):strings.Index(s, "function Remove-DiskFiles")]
	if !strings.Contains(plan, "$fn_present[([string]$fn_f)] = (Test-Path -LiteralPath") || !strings.Contains(plan, "Present = $fn_present") {
		t.Error("the plan does not record which files exist before the VM is removed")
	}
	rm := s[strings.Index(s, "function Remove-DiskFiles"):strings.Index(s, "function Remove-EmptyFolder")]
	if !strings.Contains(rm, "if ($fn_Plan.Present[$fn_f] -eq $true) { [void]$fn_deleted.Add($fn_f) } else { $fn_why = 'missing' }") {
		t.Error("a file that is gone after Remove-VM is not told apart from one that was never there")
	}
}

// Every change refuses a clustered or shielded VM and finds its VM by ID.
func TestEveryChangeIsGuarded(t *testing.T) {
	for _, a := range Actions() {
		for _, want := range []string{"Assert-VmChangeable $vm", "Get-TargetVm (Get-Text $p 'vmId')", "    Import-HyperV\n"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s lacks %s", a.Name, want)
			}
		}
	}
}

// A state change asks for the number the VMMS service defines.
func TestStateCodes(t *testing.T) {
	want := map[string]string{
		"vm_start": "Invoke-VmStateChange $vm 2 'running'", "vm_resume": "Invoke-VmStateChange $vm 2 'running'",
		"vm_save": "Invoke-VmStateChange $vm 6 'saved'", "vm_pause": "Invoke-VmStateChange $vm 9 'paused'",
		"vm_turn_off": "Invoke-VmStateChange $vm 3 'off'", "vm_reset": "Invoke-VmStateChange $vm 11 'running'",
	}
	for name, call := range want {
		if !strings.Contains(script(t, name), call) {
			t.Errorf("%s does not call %s", name, call)
		}
	}
	if !strings.Contains(script(t, "vm_start"), "'hypervisor_not_running'") {
		t.Error("start does not refuse a missing hypervisor")
	}
}
