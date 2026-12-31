package settings

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/guardian"
)

const (
	vmID  = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	svcID = "2497f4de-e9fa-4204-80e4-4b75c46419c0" // Time Synchronization, from core/testdata/real
	vm    = `"vmId":"` + vmID + `","vmName":"hv-guest-1"`
)

// The settings catalog needs the foundation's: its drops name the foundation's reads.
func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(append(core.Actions(), guardian.Actions()...), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

func lookup(t *testing.T, name string) winmod.Action {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a
}

// ADR-0099 section 4 (WP-SET): name, tier, permission, timeout, wait, subject, drops and what the action puts in its audit row.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm            rbac.Permission
		timeout         int
		wait            time.Duration
		confirm, stepUp bool
	}
	const m = time.Minute
	manage, destroy := rbac.PermHyperVManage, rbac.PermHyperVDestroy
	want := map[string]row{
		"vm_set_general":     {manage, 120, 5 * m, true, false},
		"vm_set_processor":   {manage, 120, 5 * m, true, false},
		"vm_set_memory":      {manage, 120, 5 * m, true, false},
		"vm_set_firmware":    {manage, 120, 5 * m, true, false},
		"vm_tpm_enable":      {manage, 120, 5 * m, true, false},
		"vm_tpm_disable":     {destroy, 120, 2 * m, true, true},
		"vm_upgrade_version": {destroy, 300, 2 * m, true, true},
		"vm_integration_set": {manage, 60, 5 * m, true, false},
		"vm_metering_set":    {manage, 60, 5 * m, false, false},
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
		// Single Hyper-V calls: no operation, no reservation, no runner, no registered VM IDs, and nothing that ends the guest's run.
		if a.Operation != "" || a.Reserve != nil || a.Registered || a.NoHold || a.EndsVM {
			t.Errorf("%s is not a single call: %+v", name, a)
		}
		if strings.Join(a.AuditFromResult, ",") != "old,new" {
			t.Errorf("%s audits %v, want old and new", name, a.AuditFromResult)
		}
		drops := "hyperv.vm_list,hyperv.vm_get,hyperv.tasks"
		if name == "vm_tpm_enable" || name == "vm_tpm_disable" {
			// and the VM's TPM read, which the destination check of a move or failover reads (ADR-0115 section 8.3)
			drops += ",hyperv.vm_tpm_status"
		}
		if strings.Join(a.Invalidates, ",") != drops {
			t.Errorf("%s drops %v: the VM's reads only, never the inventory or the status", name, a.Invalidates)
		}
	}
	if len(Actions()) != len(want) {
		t.Errorf("%d actions, want %d", len(Actions()), len(want))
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

// Every change finds its VM by ID first, refuses a clustered or shielded VM and one Hyper-V is busy with or whose creation was
// interrupted, and answers with a re-read row. None starts a job of its own, a runner or a background task.
func TestEveryChangeIsGuarded(t *testing.T) {
	for _, a := range Actions() {
		for _, want := range []string{"Assert-VmChangeable $vm", "Assert-VmSettable $vm", "Get-TargetVm (Get-Text $p 'vmId')", "    Import-HyperV\n", "Write-SetResult $fresh"} {
			if !strings.Contains(a.Script, want) {
				t.Errorf("%s lacks %s", a.Name, want)
			}
		}
		body := a.Script[strings.LastIndex(a.Script, "try {"):]
		for _, bad := range []string{"Start-VmmsJob", "New-OpJournal", "Start-HvOperation", "-AsJob", "Remove-"} {
			if strings.Contains(body, bad) {
				t.Errorf("%s calls %s", a.Name, bad)
			}
		}
	}
}

// The settings that only a VM that is off can change are tried and refused with vm_must_be_off by Hyper-V's own invalid-state code,
// by number; a field the console lets a running VM change is not turned into that refusal by the fallback.
func TestOffOnlyFieldsAreMappedByCode(t *testing.T) {
	s := lookup(t, "vm_set_general").Script
	fn := s[strings.Index(s, "function Stop-ForSetError"):]
	fn = fn[:strings.Index(fn[1:], "\nfunction ")+1]
	for _, want := range []string{"'ErrorCode'", "'32775'", "'vm_must_be_off'", "$fn_OffOnly"} {
		if !strings.Contains(fn, want) {
			t.Errorf("Stop-ForSetError lacks %s", want)
		}
	}
	if strings.Contains(fn, ".Message") {
		t.Error("Stop-ForSetError reads a message")
	}
	for name, off := range map[string]string{
		"vm_set_general": "Stop-ForSetError $_ $vm $true", "vm_set_firmware": "Stop-ForSetError $_ $vm $true",
		"vm_set_processor": "($names -contains 'count')", "vm_set_memory": "(Test-Param 'dynamic')",
	} {
		if !strings.Contains(lookup(t, name).Script, off) {
			t.Errorf("%s does not say which of its fields need the VM off (%s)", name, off)
		}
	}
	for _, name := range []string{"vm_integration_set", "vm_metering_set"} {
		if !strings.Contains(lookup(t, name).Script, "Stop-ForSetError $_ $vm $false") {
			t.Errorf("%s may be changed while the VM runs", name)
		}
	}
}

func TestParametersAndConfirmations(t *testing.T) {
	c := catalog(t)
	for _, name := range []string{"vm_set_general", "vm_set_memory", "vm_tpm_enable", "vm_tpm_disable", "vm_upgrade_version", "vm_integration_set", "vm_metering_set"} {
		a, _ := c.Lookup("hyperv." + name)
		for _, bad := range []string{`{}`, `{"vmId":"hv-guest-1","vmName":"x"}`, `{"vmId":"*","vmName":"x"}`, `{"vmId":"` + vmID + `"}`, `{"vmId":"` + vmID + `","vmName":" x"}`} {
			if _, err := a.Validate(json.RawMessage(bad)); err == nil {
				t.Errorf("%s took %s", name, bad)
			}
		}
	}
	// The typed text is the VM's name: "hyperv.vm_tpm_disable:<vmName>".
	off := lookup(t, "vm_tpm_disable")
	ck, err := off.Validate(json.RawMessage(`{` + vm + `}`))
	if err != nil || ck.Subject != "hv-guest-1" || off.ConfirmText(ck.Subject) != "hyperv.vm_tpm_disable:hv-guest-1" {
		t.Errorf("tpm off: %v %+v", err, ck)
	}
	// A parameter the action does not declare, and the server's own, are refused.
	for _, bad := range []string{`{` + vm + `,"deleteFiles":true}`, `{` + vm + `,"_hold":true}`} {
		if _, err := off.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("tpm off took %s", bad)
		}
	}
}

// A change names at least one setting; a name must be a name; the creation marker is not for hands.
func TestGeneralParameters(t *testing.T) {
	a := lookup(t, "vm_set_general")
	if !a.Gated {
		t.Error("a rename must pass the server's gate, which refuses it while an operation is open")
	}
	good := []string{
		`{` + vm + `,"newName":"web 2"}`, `{` + vm + `,"notes":""}`, `{` + vm + `,"notes":"the web server"}`,
		`{` + vm + `,"autoStartAction":"start_if_running","autoStartDelay":30,"autoStopAction":"shut_down","checkpointType":"production_only","autoCheckpoints":false}`,
	}
	for _, g := range good {
		if _, err := a.Validate(json.RawMessage(g)); err != nil {
			t.Errorf("%s refused: %v", g, err)
		}
	}
	bad := []string{
		`{` + vm + `}`, `{` + vm + `,"newName":""}`, `{` + vm + `,"newName":"a/b"}`, `{` + vm + `,"newName":"x*"}`, `{` + vm + `,"newName":" x"}`,
		`{` + vm + `,"notes":"EasyRMM:creating:abc"}`, `{` + vm + `,"autoStartAction":"always"}`, `{` + vm + `,"autoStartDelay":-1}`,
		`{` + vm + `,"autoStartDelay":86401}`, `{` + vm + `,"autoStopAction":"Save"}`, `{` + vm + `,"checkpointType":"standard2"}`, `{` + vm + `,"autoCheckpoints":"yes"}`,
	}
	for _, b := range bad {
		if _, err := a.Validate(json.RawMessage(b)); err == nil {
			t.Errorf("%s accepted", b)
		}
	}
}

func TestProcessorAndFirmwareParameters(t *testing.T) {
	cpu := lookup(t, "vm_set_processor")
	for _, g := range []string{`{` + vm + `,"count":4}`, `{` + vm + `,"reserve":0,"maximum":50,"weight":200,"compatibility":true,"nested":true}`} {
		if _, err := cpu.Validate(json.RawMessage(g)); err != nil {
			t.Errorf("%s refused: %v", g, err)
		}
	}
	for _, b := range []string{`{` + vm + `}`, `{` + vm + `,"count":0}`, `{` + vm + `,"count":241}`, `{` + vm + `,"reserve":101}`, `{` + vm + `,"maximum":0}`, `{` + vm + `,"weight":0}`, `{` + vm + `,"nested":1}`} {
		if _, err := cpu.Validate(json.RawMessage(b)); err == nil {
			t.Errorf("%s accepted", b)
		}
	}
	fw := lookup(t, "vm_set_firmware")
	for _, g := range []string{`{` + vm + `,"secureBoot":false}`, `{` + vm + `,"template":"MicrosoftUEFICertificateAuthority"}`, `{` + vm + `,"bootOrder":"1,0,2"}`, `{` + vm + `,"bootOrder":"0"}`} {
		if _, err := fw.Validate(json.RawMessage(g)); err != nil {
			t.Errorf("%s refused: %v", g, err)
		}
	}
	for _, b := range []string{`{` + vm + `}`, `{` + vm + `,"template":"microsoft_windows"}`, `{` + vm + `,"bootOrder":"1;0"}`, `{` + vm + `,"bootOrder":"a"}`, `{` + vm + `,"bootOrder":""}`, `{` + vm + `,"bootOrder":"1,"}`} {
		if _, err := fw.Validate(json.RawMessage(b)); err == nil {
			t.Errorf("%s accepted", b)
		}
	}
}

// The memory rules Hyper-V holds are checked before a job exists, on the values the request names: 2 MiB steps, minimum <= startup <= maximum.
func TestMemoryRules(t *testing.T) {
	a := lookup(t, "vm_set_memory")
	for _, g := range []string{
		`{` + vm + `,"startupMb":2048}`, `{` + vm + `,"dynamic":true,"startupMb":2048,"minimumMb":512,"maximumMb":8192,"buffer":20,"priority":50}`,
		`{` + vm + `,"dynamic":false}`, `{` + vm + `,"maximumMb":4096}`, `{` + vm + `,"startupMb":1024,"maximumMb":1024,"minimumMb":1024}`,
	} {
		if _, err := a.Validate(json.RawMessage(g)); err != nil {
			t.Errorf("%s refused: %v", g, err)
		}
	}
	for _, b := range []string{
		`{` + vm + `}`, `{` + vm + `,"startupMb":2049}`, `{` + vm + `,"startupMb":16}`, `{` + vm + `,"minimumMb":4096,"maximumMb":2048}`,
		`{` + vm + `,"minimumMb":4096,"startupMb":2048}`, `{` + vm + `,"startupMb":4096,"maximumMb":2048}`, `{` + vm + `,"buffer":4}`, `{` + vm + `,"priority":101}`,
		`{` + vm + `,"startupMb":"2048"}`,
	} {
		if _, err := a.Validate(json.RawMessage(b)); err == nil {
			t.Errorf("%s accepted", b)
		}
	}
	// The script holds the same rules against the VM's current values, and tells the person which number is wrong.
	s := a.Script
	for _, want := range []string{"'memory_rule'", "32", "% 2 -ne 0", "$minimum -gt $startup", "$startup -gt $maximum", "Get-VMMemory"} {
		if !strings.Contains(s, want) {
			t.Errorf("vm_set_memory lacks %s", want)
		}
	}
}

// An integration service is named by its GUID, never by its (translated) name, and the script finds it among the VM's own.
func TestIntegrationByGUID(t *testing.T) {
	a := lookup(t, "vm_integration_set")
	if _, err := a.Validate(json.RawMessage(`{` + vm + `,"serviceId":"` + svcID + `","enabled":false}`)); err != nil {
		t.Error(err)
	}
	for _, b := range []string{`{` + vm + `,"enabled":false}`, `{` + vm + `,"serviceId":"` + svcID + `"}`, `{` + vm + `,"serviceId":"Time Synchronization","enabled":true}`, `{` + vm + `,"serviceId":"*","enabled":true}`} {
		if _, err := a.Validate(json.RawMessage(b)); err == nil {
			t.Errorf("%s accepted", b)
		}
	}
	if !strings.Contains(a.Script, "Get-TargetIntegration $vm (Get-Text $p 'serviceId')") {
		t.Error("the service is not found by its GUID among the VM's own")
	}
}

func TestMeteringModes(t *testing.T) {
	a := lookup(t, "vm_metering_set")
	for _, m := range []string{"enable", "disable", "reset"} {
		if _, err := a.Validate(json.RawMessage(`{` + vm + `,"mode":"` + m + `"}`)); err != nil {
			t.Errorf("%s refused: %v", m, err)
		}
	}
	for _, b := range []string{`{` + vm + `}`, `{` + vm + `,"mode":"on"}`, `{` + vm + `,"mode":"Reset"}`} {
		if _, err := a.Validate(json.RawMessage(b)); err == nil {
			t.Errorf("%s accepted", b)
		}
	}
	// Metering is a tier 1 change by a Technician's permission, no confirmation.
	if a.NeedsConfirm() || a.NeedsStepUp() {
		t.Error("metering asks for a confirmation")
	}
	for _, want := range []string{"'metering_off'", "Reset-VMResourceMetering", "Enable-VMResourceMetering", "Disable-VMResourceMetering"} {
		if !strings.Contains(a.Script, want) {
			t.Errorf("vm_metering_set lacks %s", want)
		}
	}
}

// The TPM is turned on and off only for a generation 2 VM that is off; turning it on makes the VM's local key protector once.
func TestTPMScripts(t *testing.T) {
	on, off := lookup(t, "vm_tpm_enable").Script, lookup(t, "vm_tpm_disable").Script
	for name, s := range map[string]string{"enable": on, "disable": off} {
		for _, want := range []string{"'not_supported'", "Assert-VmOff $vm", "Get-VMSecurity"} {
			if !strings.Contains(s, want) {
				t.Errorf("tpm %s lacks %s", name, want)
			}
		}
	}
	// The TPM is tried with the protector the VM has; a local key protector is made only after Hyper-V refuses, then the TPM is tried again.
	body := on[strings.LastIndex(on, "Assert-VmOff $vm"):]
	first, keys, again := strings.Index(body, "Enable-VMTPM"), strings.Index(body, "Set-VMKeyProtector"), strings.LastIndex(body, "Enable-VMTPM")
	if first < 0 || keys < first || again < keys || !strings.Contains(body, "-NewLocalKeyProtector") || !strings.Contains(body, "$null -ne $first") {
		t.Errorf("the TPM (%d) is tried first, then the key protector (%d) only on a refusal, then the TPM again (%d)", first, keys, again)
	}
	if !strings.Contains(off, "Disable-VMTPM") {
		t.Error("tpm disable does not disable")
	}
}

// The configuration version only goes up: a VM at the newest version, or with checkpoints, is refused before the call.
func TestUpgradeVersionScript(t *testing.T) {
	s := lookup(t, "vm_upgrade_version").Script
	already, upgrade := strings.Index(s, "'already_latest'"), strings.Index(s, "Update-VMVersion")
	off := strings.Index(s, "Assert-VmOff $vm")
	if already < 0 || upgrade < 0 || off < 0 || off > upgrade || already > upgrade || !strings.Contains(s, "'has_checkpoints'") || !strings.Contains(s, "-Force") {
		t.Errorf("the checks (off %d, latest %d) must come before the upgrade (%d)", off, already, upgrade)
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

// A change answers with hvlib.Changed: done, the row, and old and new as text; nothing else.
func TestResultsAreStrict(t *testing.T) {
	const row = `{"id":"` + vmID + `","name":"a","state":"off","generation":2,"version":"12.0","cpuCount":2,"cpuUsage":0,"memoryAssigned":0,"memoryDemand":0,"memoryStartup":1,"dynamicMemory":false,"uptimeSeconds":0,"heartbeat":"","replicationHealth":"","clustered":false,"incomplete":false,"busy":false,"biosSerial":"","macs":[]}`
	data := `{"done":true,"jobId":"","row":` + row + `,"old":"{\"count\":2}","new":"{\"count\":4}"}`
	for _, a := range Actions() {
		res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`)
		if err != nil || !res.OK {
			t.Errorf("%s: %v", a.Name, err)
		}
		if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + strings.Replace(data, `"done"`, `"extra":1,"done"`, 1) + `,"error":null}`); err == nil {
			t.Errorf("%s took a field it does not declare", a.Name)
		}
	}
}

// Every refusal code the scripts print is one the console's table has a sentence for (the module-wide test), and these are the new ones.
func TestNewRefusalCodes(t *testing.T) {
	want := map[string]string{
		"memory_rule": "vm_set_memory", "vm_incomplete": "vm_set_general", "already_latest": "vm_upgrade_version",
		"has_checkpoints": "vm_upgrade_version", "metering_off": "vm_metering_set",
	}
	for code, action := range want {
		if !strings.Contains(lookup(t, action).Script, "'"+code+"'") {
			t.Errorf("%s does not print %s", action, code)
		}
	}
}
