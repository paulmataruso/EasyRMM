package transfer

import (
	"encoding/json"
	"os"
	"regexp"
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

const (
	vmID = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	ckID = "b1ff204a-031a-4097-8b66-7d5b4533771d"
	opID = "0a5c28d8-9d52-4a3e-9d9a-6f6c59d75a14"
)

// The transfer's drops name the foundation's reads: its catalog needs theirs.
func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(append(append(append(core.Actions(), storage.Actions()...), network.Actions()...), checkpoints.Actions()...), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// legacy are the five actions of wave 1 (export, import, move): the image actions of wave 2 are tested in iso_test.go.
func legacy() []winmod.Action {
	var out []winmod.Action
	for _, a := range Actions() {
		if !strings.HasPrefix(a.Name, "hyperv.iso_") && a.Name != ActionExportShare && a.Name != ActionShareCheck {
			out = append(out, a)
		}
	}
	return out
}

// ADR-0099 section 4 and the brief: tier, permission, timeout, wait, subject, operation kind, reserve, EndsVM and drops of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		timeout       int
		confirm       bool
		subject, kind string
		reserve, ends bool
		invalidates   string
		guard         bool
		keep          time.Duration
	}
	const m = time.Minute
	drop3 := "hyperv.vm_list,hyperv.vm_get,hyperv.tasks"
	dropImport := drop3 + ",hyperv.vhd_list,hyperv.switch_list"
	dropMove := drop3 + ",hyperv.vhd_list"
	want := map[string]row{
		"vm_export":         {120, false, "", "write", true, false, drop3, true, 7 * 24 * time.Hour},
		"checkpoint_export": {120, false, "", "write", true, false, "hyperv.tasks,hyperv.vm_get,hyperv.checkpoint_list", true, 7 * 24 * time.Hour},
		"import_check":      {300, false, "", "check", false, false, "", false, time.Hour},
		"vm_import":         {180, true, "vmName", "import", true, false, dropImport, false, 7 * 24 * time.Hour},
		"vm_move_storage":   {120, true, "vmName", "storage_move", true, true, dropMove, true, 7 * 24 * time.Hour},
		"vhd_move":          {120, true, "vmName", "storage_move", true, true, dropMove, true, 7 * 24 * time.Hour},
	}
	c := catalog(t)
	if len(legacy()) != len(want) {
		t.Fatalf("%d actions, want %d", len(legacy()), len(want))
	}
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != rbac.PermHyperVManage || a.Timeout != w.timeout || a.Wait != 5*m || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() {
			t.Errorf("%s: perm %s timeout %d wait %v confirm %v stepUp %v", name, a.Permission, a.Timeout, a.Wait, a.NeedsConfirm(), a.NeedsStepUp())
		}
		if a.Subject != w.subject || a.Operation != w.kind || (a.Reserve != nil) != w.reserve || a.EndsVM != w.ends || (a.Guard != nil) != w.guard {
			t.Errorf("%s: subject %q operation %q reserve %v ends %v guard %v", name, a.Subject, a.Operation, a.Reserve != nil, a.EndsVM, a.Guard != nil)
		}
		if got := strings.Join(a.Invalidates, ","); got != w.invalidates {
			t.Errorf("%s drops %q, want %q", name, got, w.invalidates)
		}
		if !a.Changes || a.Keep != w.keep || a.NoHold || a.Registered || a.Control != "" || a.Quick || a.IsNative() {
			t.Errorf("%s: changes %v keep %v noHold %v registered %v", name, a.Changes, a.Keep, a.NoHold, a.Registered)
		}
		if a.Destructive {
			t.Errorf("%s is destructive: no wave-1 transfer deletes anything", name)
		}
	}
}

// The drops are the package's own and the foundation's reads: never the inventory or the status (the cluster guard and the alerts read
// them). The other packages' lists are the integrator's F1 drops: the disk, switch and checkpoint lists.
func TestDropsAreOwnAndCoreReadsOnly(t *testing.T) {
	core := map[string]bool{"hyperv.vm_list": true, "hyperv.vm_get": true, "hyperv.tasks": true, "hyperv.vhd_list": true, "hyperv.switch_list": true, "hyperv.checkpoint_list": true}
	for _, a := range legacy() {
		for _, n := range a.Invalidates {
			if !core[n] {
				t.Errorf("%s drops %s, which is not a read of this package or of the foundation", a.Name, n)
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

func validate(t *testing.T, name, params string) (*winmod.Checked, error) {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a.Validate(json.RawMessage(params))
}

func TestParametersAndConfirmations(t *testing.T) {
	good := map[string]string{
		"vm_export":         `{"vmId":"` + vmID + `","vmName":"a","path":"D:\\Export","sizeMb":2048,"opId":"` + opID + `"}`,
		"checkpoint_export": `{"vmId":"` + vmID + `","vmName":"a","checkpointId":"` + ckID + `","path":"D:\\Export","opId":"` + opID + `"}`,
		"import_check":      `{"path":"D:\\Export\\a","opId":"` + opID + `"}`,
		"vm_import":         `{"path":"D:\\Export\\a","vmName":"a","mode":"newId","switchId":"` + ckID + `","opId":"` + opID + `"}`,
		"vm_move_storage":   `{"vmId":"` + vmID + `","vmName":"a","path":"E:\\VMs\\a","sizeMb":4096,"opId":"` + opID + `"}`,
		"vhd_move":          `{"vmId":"` + vmID + `","vmName":"a","controller":"scsi","number":0,"location":1,"diskPath":"D:\\VMs\\a.vhdx","path":"E:\\Disks","opId":"` + opID + `"}`,
	}
	for name, p := range good {
		if _, err := validate(t, name, p); err != nil {
			t.Errorf("%s refused its good request: %v", name, err)
		}
		// Every action is an operation: its ID is required, and a request without it is refused.
		without := regexp.MustCompile(`,?"opId":"[^"]*"`).ReplaceAllString(p, "")
		if _, err := validate(t, name, without); err == nil {
			t.Errorf("%s took a request without an operation ID", name)
		}
	}
	bad := map[string][]string{
		"vm_export": {
			`{"vmId":"*","vmName":"a","path":"D:\\E","opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","path":"\\\\server\\share","opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","path":"D:\\E\\..\\F","opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","path":"D:\\E","sizeMb":-1,"opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","path":"D:\\E","sizeMb":"big","opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","path":"D:\\E","opId":"` + opID + `","_reserved":{}}`,
		},
		"checkpoint_export": {`{"vmId":"` + vmID + `","vmName":"a","checkpointId":"snap","path":"D:\\E","opId":"` + opID + `"}`},
		"import_check":      {`{"path":"relative\\path","opId":"` + opID + `"}`, `{"path":"D:\\E","opId":"` + opID + `","mode":"register"}`},
		"vm_import": {
			`{"path":"D:\\E","vmName":"a","mode":"copy","opId":"` + opID + `"}`,
			`{"path":"\\\\fs\\s\\E","vmName":"a","opId":"` + opID + `"}`,
			`{"path":"D:\\E","vmName":" a","opId":"` + opID + `"}`,
			`{"path":"D:\\E","opId":"` + opID + `"}`,
			`{"path":"D:\\E","vmName":"a","switchId":"external","opId":"` + opID + `"}`,
		},
		"vm_move_storage": {
			`{"vmId":"` + vmID + `","vmName":"a","path":"E:\\Folder*","opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","path":"E:\\F","scope":"disks","opId":"` + opID + `"}`,
		},
		"vhd_move": {
			`{"vmId":"` + vmID + `","vmName":"a","controller":"scsi","number":0,"location":1,"path":"E:\\Disks","opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","controller":"sata","number":0,"location":1,"diskPath":"D:\\a.vhdx","path":"E:\\Disks","opId":"` + opID + `"}`,
			`{"vmId":"` + vmID + `","vmName":"a","controller":"scsi","number":0,"location":1,"diskPath":"\\\\server\\a.vhdx","path":"E:\\Disks","opId":"` + opID + `"}`,
		},
	}
	for name, list := range bad {
		for _, p := range list {
			if _, err := validate(t, name, p); err == nil {
				t.Errorf("%s took %s", name, p)
			}
		}
	}
}

// Tier 2 is "<action>:<subject>" with the VM's name; tier 1 asks nothing.
func TestConfirmationText(t *testing.T) {
	c := catalog(t)
	imp, _ := c.Lookup("hyperv.vm_import")
	ck, err := imp.Validate(json.RawMessage(`{"path":"D:\\E\\a","vmName":"web-1","opId":"` + opID + `"}`))
	if err != nil || ck.Subject != "web-1" || imp.ConfirmText(ck.Subject) != "hyperv.vm_import:web-1" {
		t.Errorf("import: %v %+v", err, ck)
	}
	mv, _ := c.Lookup("hyperv.vm_move_storage")
	ck, err = mv.Validate(json.RawMessage(`{"vmId":"` + vmID + `","vmName":"web-1","path":"E:\\V","opId":"` + opID + `"}`))
	if err != nil || ck.Subject != "web-1" || mv.ConfirmText(ck.Subject) != "hyperv.vm_move_storage:web-1" {
		t.Errorf("move: %v %+v", err, ck)
	}
	for _, n := range []string{"vm_export", "checkpoint_export", "import_check"} {
		a, _ := c.Lookup("hyperv." + n)
		if a.NeedsConfirm() || a.NeedsStepUp() {
			t.Errorf("%s asks for a confirmation", n)
		}
	}
}

// The reservation is on the destination's drive letter, from the console's estimate; an import in place reserves nothing (share_test.go has the copy).
func TestReserve(t *testing.T) {
	c := catalog(t)
	for _, n := range []string{"vm_export", "checkpoint_export", "vm_move_storage", "vhd_move"} {
		a, _ := c.Lookup("hyperv." + n)
		got := a.Reserve(map[string]any{"path": `D:\Exports`, "sizeMb": int64(2048)})
		if len(got) != 1 || got[0].VolumeID != "d" || got[0].Bytes != 2048<<20 {
			t.Errorf("%s reserves %+v", n, got)
		}
		if got := a.Reserve(map[string]any{"path": `D:\Exports`}); len(got) != 0 {
			t.Errorf("%s reserves %+v for no estimate", n, got)
		}
		if got := a.Reserve(map[string]any{"path": `\\server\share`, "sizeMb": int64(10)}); len(got) != 0 {
			t.Errorf("%s reserves %+v on a network path", n, got)
		}
	}
	a, _ := c.Lookup("hyperv.import_check")
	if a.Reserve != nil {
		t.Errorf("import_check reserves space")
	}
	a, _ = c.Lookup("hyperv.vm_import")
	if got := a.Reserve(map[string]any{"path": `D:\Export\a`, "sizeMb": int64(10)}); len(got) != 0 {
		t.Errorf("an import in place reserves %+v", got)
	}
}

// A request for a clustered VM is refused before a job exists, from the inventory the server last read; import has no VM yet.
func TestClusteredGuard(t *testing.T) {
	inv := func(string, time.Duration) (json.RawMessage, bool) {
		b, _ := json.Marshal(map[string]any{"total": 1, "truncated": false, "vms": []map[string]any{{"id": vmID, "name": "a", "state": "off", "clustered": true}}})
		return b, true
	}
	for _, a := range legacy() {
		switch a.Name {
		case "hyperv.import_check", "hyperv.vm_import":
			if a.Guard != nil {
				t.Errorf("%s has a cluster guard but names no VM", a.Name)
			}
		default:
			if e, ok := apperr.As(a.Guard(inv, map[string]any{"vmId": vmID})); !ok || e.Code != "clustered_vm" {
				t.Errorf("%s: %v", a.Name, e)
			}
		}
	}
}

func TestResultsAreStrict(t *testing.T) {
	c := catalog(t)
	started := `{"opId":"` + opID + `","jobId":null,"state":"running","revision":3,"epoch":1,"alreadyStarted":false}`
	checked := `{"opId":"` + opID + `","name":"a","id":"` + vmID + `","generation":2,"version":"12.0","root":"D:\\E\\a","vmcx":"D:\\E\\a\\Virtual Machines\\x.vmcx","idInUse":false,` +
		`"disks":[{"kind":"disk","name":"d.vhdx","path":"D:\\E\\a\\Virtual Hard Disks\\d.vhdx","state":"repointed"}],` +
		`"adapters":[{"name":"Network Adapter","switchId":"` + ckID + `","switchMissing":true}],` +
		`"problems":[{"code":33012,"message":"Could not find Ethernet switch 'x'.","kind":"adapter"}]}`
	ok := map[string]string{"vm_export": started, "checkpoint_export": started, "vm_import": started, "vm_move_storage": started, "vhd_move": started, "import_check": checked}
	for name, data := range ok {
		a, _ := c.Lookup("hyperv." + name)
		res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`)
		if err != nil || !res.OK {
			t.Errorf("%s: %v", name, err)
		}
		if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + strings.Replace(data, `"opId"`, `"extra":1,"opId"`, 1) + `,"error":null}`); err == nil {
			t.Errorf("%s took a field it does not declare", name)
		}
	}
}

func steps(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile("src/steps.psm1")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func lib(t *testing.T) string {
	t.Helper()
	b, err := os.ReadFile("src/lib.txt")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

const (
	sharedFrom = "# ==== planned virtual machines (WP-T)"
	sharedTo   = "# ==== end of the shared block ===="
)

func sharedBlock(t *testing.T, text string) string {
	t.Helper()
	i, j := strings.Index(text, sharedFrom), strings.Index(text, sharedTo)
	if i < 0 || j < i {
		t.Fatal("a file has no shared block")
	}
	return text[i : j+len(sharedTo)]
}

// The steps file cannot see the scripts' library and the scripts cannot see the steps file, so the planned-VM helpers are in both; one
// copy changing alone would make the check, the start and the runner disagree.
func TestSharedBlockIsIdentical(t *testing.T) {
	if sharedBlock(t, lib(t)) != sharedBlock(t, steps(t)) {
		t.Fatal("the shared block of src/lib.txt and src/steps.psm1 differ")
	}
	if strings.Contains(sharedBlock(t, steps(t)), "$p.") || strings.Contains(sharedBlock(t, steps(t)), "Test-Param") {
		t.Error("the shared block reads a request parameter, which the runner has none of")
	}
}

// Every refusal code a script of this package can print has a sentence in the console's table, whether it is printed by a script or by the steps
// file (the module-wide test reads the scripts' library; the steps file is the runner's and is read here).
func TestEveryStepRefusalHasAText(t *testing.T) {
	b, err := os.ReadFile("../../../../../web/src/pages/devices/modules/hyperv/transfer/refusals.ts")
	if err != nil {
		t.Fatal(err)
	}
	table := string(b)
	core, err := os.ReadFile("../../../../../web/src/pages/devices/modules/hyperv/core/refusals.ts")
	if err != nil {
		t.Fatal(err)
	}
	hostops, err := os.ReadFile("../../../../../web/src/pages/devices/modules/hyperv/hostops/refusals.ts")
	if err != nil {
		t.Fatal(err)
	}
	storage, err := os.ReadFile("../../../../../web/src/pages/devices/modules/hyperv/storage/refusals.ts")
	if err != nil {
		t.Fatal(err)
	}
	all := table + string(core) + string(hostops) + string(storage)
	for _, m := range regexp.MustCompile(`Stop-With\s+'([a-z][a-z0-9_]*)'`).FindAllStringSubmatch(steps(t)+lib(t), -1) {
		if !regexp.MustCompile(`(?m)^\s*` + m[1] + `:\s*"`).MatchString(all) {
			t.Errorf("the refusal %q has no text in the console's tables", m[1])
		}
	}
}

// Nothing in the steps deletes a file but through the module's helpers, starts background work or cancels a Hyper-V job (the runner never
// cancels; only job_cancel does), and a write goes through a staging folder that Roll back can name.
func TestStepsKeepTheRules(t *testing.T) {
	s := steps(t)
	// The export to a share and the import with copy delete through their two guarded functions of the share block (share_test.go); nothing
	// else in the file may delete.
	for _, fn := range []string{"Remove-TxOwnedFile", "Remove-TxEmptyFolder"} {
		start := strings.Index(s, "function "+fn)
		s = s[:start] + s[start+1+strings.Index(s[start+1:], "\nfunction "):]
	}
	for _, bad := range []string{"Remove-Item", "].Delete(", ".Delete(", "Start-Job", "Start-ThreadJob", "-AsJob", "[powershell]::Create", "Start-Process",
		"RequestStateChange", "TerminateJob", "Stop-Job", "KillJob", "Invoke-Expression", "$env:", "-ComputerName", "-CimSession"} {
		if strings.Contains(s, bad) {
			t.Errorf("the steps file contains %s", bad)
		}
	}
	// The only thing ever destroyed is a planned system: never a registered VM.
	fn := s[strings.Index(s, "function Remove-TxPlanned"):]
	fn = fn[:strings.Index(fn[1:], "\nfunction ")+1]
	if !strings.Contains(fn, "'Msvm_PlannedComputerSystem'") || strings.Contains(fn, "Msvm_ComputerSystem") {
		t.Error("Remove-TxPlanned does not look at planned systems only")
	}
	for _, want := range []string{".easyrmm-partial-", "Remove-FileSafely", "Remove-FolderIfEmpty", "Add-OpOutput $E 'stagingFolder'", "Add-OpOutput $E 'plannedVm'", "Add-OpOutput $E 'folder' $dest"} {
		if !strings.Contains(s, want) {
			t.Errorf("the steps file lacks %s", want)
		}
	}
	// An output is written down, and saved, before the effect that makes it.
	i, j := strings.Index(s, "function Invoke-Step-write-job"), strings.Index(s, "-MethodName ExportSystemDefinition")
	k := strings.Index(s[i:], "Save-OpEntry")
	if i < 0 || j < i || k < 0 || i+k > j {
		t.Error("the staging folder is not written down before the export is started")
	}
	// The move itself is one function, and each of its two callers (one disk, the machine's files) records both ends first.
	move := s[strings.Index(s, "function Invoke-Step-storage_move-move"):]
	move = move[:strings.Index(move, "function Test-Step-storage_move-move")]
	calls := strings.Split(move, "Start-TxStorageMove $sys")
	if len(calls) != 3 || !strings.Contains(calls[0], "Save-OpEntry") || !strings.Contains(calls[1], "Save-OpEntry") || strings.Count(s, "-MethodName MigrateVirtualSystemToHost") != 1 {
		t.Error("both ends of a move are not written down before it is started")
	}
}

// The two ways out of an import that is not finished: Roll back destroys the planned VM and nothing else, and the move has none (the VM is
// changed only by Hyper-V's own atomic move).
func TestSequencesAndRollbacks(t *testing.T) {
	imp := script(t, "vm_import")
	for _, want := range []string{"name = 'define'", "name = 'check_disks'", "name = 'adapters'", "name = 'realize'", "rollback = 'destroy_planned'", "Start-HvOperation 'import' 'vm_import'", "'staging_path'", "'exists'"} {
		if !strings.Contains(imp, want) {
			t.Errorf("vm_import lacks %s", want)
		}
	}
	exp := script(t, "vm_export")
	for _, want := range []string{"name = 'job'", "writing = $true", "onFail = 'end'", "rollback = 'delete_staged'", "name = 'promote'", "Start-HvOperation 'write' 'vm_export'", "Assert-SpaceReserve", "Assert-HostPath"} {
		if !strings.Contains(exp, want) {
			t.Errorf("vm_export lacks %s", want)
		}
	}
	mv := body(t, "vm_move_storage")
	if !strings.Contains(mv, "Start-HvOperation 'storage_move' 'vm_move_storage'") || strings.Contains(mv, "rollback") || !strings.Contains(mv, "Assert-SpaceReserve") {
		t.Error("vm_move_storage is not one atomic step with a space check")
	}
	// One disk: the move, then the record that the disk at its new place is in use. Nothing rolls either back.
	disk := body(t, "vhd_move")
	if !strings.Contains(disk, "Start-HvOperation 'storage_move' 'vhd_move'") || !strings.Contains(disk, "name = 'keep'") || strings.Contains(disk, "rollback") || !strings.Contains(disk, "Assert-SpaceReserve") {
		t.Error("vhd_move is not a move with a space check and the record of the disk")
	}
	chk := script(t, "import_check")
	for _, want := range []string{"New-OpJournal $fn_OpId 'check' 'import_check'", "Set-Prop $fn_e 'inline' $true", "Add-OpOutput $fn_entry 'plannedVm'", "Remove-TxPlanned ([string]$fn_o.value)"} {
		if !strings.Contains(chk, want) {
			t.Errorf("import_check lacks %s", want)
		}
	}
	if cb := body(t, "import_check"); strings.Contains(cb, "Start-HvOperation") || strings.Contains(cb, "RealizePlannedSystem") || strings.Contains(chk, "-MethodName RealizePlannedSystem") {
		t.Error("import_check starts an operation of the runner or registers a virtual machine")
	}
	// A planned VM is journaled before it is made when its ID is known, and the disks of an import are taken from its folder only.
	st := steps(t)
	const known = "Add-OpOutput $E 'plannedVm' $expect"
	i, j := strings.Index(st, "function Invoke-Step-import-define"), strings.Index(st, "Import-TxPlanned $vmcx")
	if at := strings.Index(st[i:], known); !strings.Contains(st[i:], known) || at+i > j {
		t.Error("a planned VM with a known ID is not written down before it is made")
	}
}

// The package's own text of a script: the body, without the libraries the generator put in front of it.
func body(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile("src/" + name + ".body")
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

func script(t *testing.T, name string) string {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a.Script
}

// Every action that names a VM refuses a clustered or shielded one and finds it by ID, in the script as well.
func TestVMActionsAreGuarded(t *testing.T) {
	for _, n := range []string{"vm_export", "checkpoint_export", "vm_move_storage", "vhd_move"} {
		s := script(t, n)
		for _, want := range []string{"Assert-VmChangeable $vm", "Get-TargetVm (Get-Text $p 'vmId') (Get-Text $p 'vmName')", "Assert-VmNotBusy $vm", "    Import-HyperV\n"} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %s", n, want)
			}
		}
	}
	if !strings.Contains(script(t, "checkpoint_export"), "Get-TargetCheckpoint") {
		t.Error("checkpoint_export does not find the checkpoint by ID")
	}
}
