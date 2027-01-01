package ops

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/checkpoints"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/lifecycle"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/network"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/storage"
)

const (
	opID = "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22"
	vmID = "9b1c0e44-6f0a-4e0b-8a52-2c7d1f3a9e10"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(append(append(append(append(core.Actions(), storage.Actions()...), network.Actions()...), checkpoints.Actions()...), lifecycle.Actions()...), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// ADR-0099 section 4, "Operations": tier, permission, timeout, wait and freshness of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm            rbac.Permission
		timeout         int
		wait            time.Duration
		confirm, stepUp bool
		changes         bool
	}
	const m = time.Minute
	want := map[string]row{
		"op_status":        {rbac.PermHyperVView, 60, 0, false, false, false},
		"runner_repair":    {rbac.PermHyperVManage, 60, 5 * m, true, false, true},
		"job_cancel":       {rbac.PermHyperVManage, 60, 5 * m, true, false, true},
		"op_resume":        {rbac.PermHyperVManage, 60, 5 * m, true, false, true},
		"op_rollback":      {rbac.PermHyperVDestroy, 60, 2 * m, true, true, true},
		"op_close":         {rbac.PermHyperVDestroy, 60, 2 * m, true, true, true},
		"hold_release":     {rbac.PermHyperVManage, 60, 2 * m, true, true, true},
		"op_pair_end":      {rbac.PermHyperVManage, 60, 5 * m, false, false, true},
		"leftovers_list":   {rbac.PermHyperVView, 120, 0, false, false, false},
		"leftovers_delete": {rbac.PermHyperVDestroy, 600, 2 * m, true, true, true},
	}
	c := catalog(t)
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.Wait != w.wait || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() != w.stepUp || a.Changes != w.changes {
			t.Errorf("%s: %+v", name, a)
		}
	}
	if len(Actions()) != len(want) {
		t.Errorf("%d actions, want %d", len(Actions()), len(want))
	}
	st, _ := c.Lookup("hyperv.op_status")
	if st.Freshness != 30*time.Second || st.Schedule != time.Hour {
		t.Errorf("op_status is read every hour and kept 30 seconds: %+v", st)
	}
	if ll, _ := c.Lookup("hyperv.leftovers_list"); ll.Freshness != 0 {
		t.Error("leftovers_list is not stored")
	}
}

// A change never drops the inventory or the status: the cluster guard and the alerts read them.
func TestDropsNeverTheInventory(t *testing.T) {
	for _, a := range Actions() {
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
	}
}

// The scripts that arm the runner carry its text, pinned; the others do not (the runner is the same text for all).
func TestOnlyTheArmingScriptsCarryTheRunner(t *testing.T) {
	arms := map[string]bool{"runner_repair": true, "op_resume": true, "op_rollback": true}
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		has := strings.Contains(a.Script, "$HvRunText = ")
		if has != arms[name] {
			t.Errorf("%s: carries the runner = %v", name, has)
		}
	}
}

func TestParameters(t *testing.T) {
	c := catalog(t)
	ok := map[string]string{
		"op_status":        `{}`,
		"runner_repair":    `{"device":"HV1"}`,
		"job_cancel":       `{"jobId":"6D2A7B0C-0E1A-4E3F-8A2B-1C9D4E5F6A70"}`,
		"op_resume":        `{"opId":"` + opID + `","epoch":1,"vmName":"vm1"}`,
		"op_rollback":      `{"opId":"` + opID + `","epoch":2,"vmName":"vm1"}`,
		"op_close":         `{"opId":"` + opID + `","epoch":2,"vmName":"vm1","housekeeping":true}`,
		"hold_release":     `{"opId":"` + opID + `","device":"HV1"}`,
		"op_pair_end":      `{"opId":"` + opID + `","epoch":3}`,
		"leftovers_delete": `{"opId":"` + opID + `","device":"HV1","items":"` + opID + `:2,` + vmID + `:0"}`,
	}
	for name, body := range ok {
		a, _ := c.Lookup("hyperv." + name)
		if _, err := a.Validate(json.RawMessage(body)); err != nil {
			t.Errorf("%s refused %s: %v", name, body, err)
		}
	}
	bad := map[string][]string{
		"op_resume":        {`{}`, `{"opId":"x","epoch":1,"vmName":"a"}`, `{"opId":"` + opID + `","vmName":"a"}`, `{"opId":"` + opID + `","epoch":0,"vmName":"a"}`},
		"op_close":         {`{"opId":"` + opID + `","vmName":"a"}`, `{"opId":"` + opID + `","epoch":"1","vmName":"a"}`},
		"op_status":        {`{"opIds":"x"}`, `{"opIds":"` + opID + `;calc"}`},
		"job_cancel":       {`{}`, `{"jobId":"a b"}`, `{"jobId":"*"}`},
		"leftovers_delete": {`{"opId":"` + opID + `","device":"a","items":"x"}`, `{"opId":"` + opID + `","device":"a","items":"` + opID + `:1;x"}`},
		"hold_release":     {`{"opId":"` + opID + `"}`},
		"op_pair_end":      {`{"opId":"` + opID + `"}`, `{"epoch":1}`, `{"opId":"` + opID + `","epoch":0}`},
	}
	for name, list := range bad {
		a, _ := c.Lookup("hyperv." + name)
		for _, body := range list {
			if _, err := a.Validate(json.RawMessage(body)); err == nil {
				t.Errorf("%s took %s", name, body)
			}
		}
	}
}

// A caller cannot send the parameters only the server sends: none is declared, so the framework refuses them as unknown.
func TestNoServerOnlyParameterIsDeclared(t *testing.T) {
	c := catalog(t)
	for _, a := range Actions() {
		for _, p := range a.Params {
			if strings.HasPrefix(p.Name, "_") {
				t.Errorf("%s declares %s", a.Name, p.Name)
			}
		}
		if _, err := mustLookup(t, c, a.Name).Validate(json.RawMessage(`{"_registeredVmIds":"x"}`)); err == nil {
			t.Errorf("%s took a server-only parameter", a.Name)
		}
	}
}

func mustLookup(t *testing.T, c *winmod.Catalog, name string) winmod.Action {
	t.Helper()
	a, ok := c.Lookup(name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a
}

// Every script reads _registeredVmIds only where a delete needs it, and refuses without it.
func TestDeletingActionsRefuseWithoutTheServersList(t *testing.T) {
	for _, name := range []string{"op_rollback", "leftovers_delete"} {
		s := mustLookup(t, catalog(t), "hyperv."+name).Script
		if !strings.Contains(s, "if (-not (Test-Param '_registeredVmIds')) { Stop-With 'command_failed'") {
			t.Errorf("%s does not refuse without the server's VM list", name)
		}
	}
}

// A failed (or any ended) entry is not "still running" and has nothing to undo: op_close answers with its real state, and op_rollback
// says it is not interrupted, whatever list came with it. The server sends the list as "" when no VM is known, which is a list.
func TestEndedEntriesAreAnsweredPlainly(t *testing.T) {
	closeText := mustLookup(t, catalog(t), "hyperv.op_close").Script
	if !strings.Contains(closeText, "@('succeeded', 'failed', 'canceled', 'rolled_back', 'abandoned') -contains") || !strings.Contains(closeText, "entry = 'ended'") {
		t.Error("op_close does not answer an ended entry with its state")
	}
	if i, j := strings.Index(closeText, "entry = 'ended'"), strings.Index(closeText, "'not_closable'"); i < 0 || j < 0 || i > j {
		t.Error("op_close refuses an ended entry as not closable before it answers it")
	}
	rb := mustLookup(t, catalog(t), "hyperv.op_rollback").Script
	i, j := strings.Index(rb, "Stop-With 'not_interrupted' 'This operation has ended"), strings.Index(rb, "if (-not (Test-Param '_registeredVmIds'))")
	if i < 0 || j < 0 || i > j {
		t.Error("op_rollback does not say an ended entry has nothing to undo before it asks for the VM list")
	}
}

// Every change of a record is a control the server's gate checks before the job exists, and the actions that delete or list leftovers
// (and Roll back, which may delete what a step staged) get the server's list of VM IDs. Without these the gate never sees them: Roll back
// and Delete leftovers would reach the host with no list and refuse, and a Close or Release would never touch the server's record.
func TestControlsAndRegisteredAreWired(t *testing.T) {
	control := map[string]string{
		"op_resume": winmod.ControlResume, "op_rollback": winmod.ControlRollback, "op_close": winmod.ControlClose,
		"hold_release": winmod.ControlHoldRelease, "job_cancel": winmod.ControlJobCancel, "op_pair_end": winmod.ControlPairEnd,
	}
	registered := map[string]bool{"op_rollback": true, "leftovers_list": true, "leftovers_delete": true}
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		if a.Control != control[name] {
			t.Errorf("%s: control %q, want %q", name, a.Control, control[name])
		}
		if a.Registered != registered[name] {
			t.Errorf("%s: registered %v, want %v", name, a.Registered, registered[name])
		}
	}
}

// op_pair_end ends only a waiting receive, never one whose VM is here, and answers an ended entry with its real state.
func TestPairEndReleasesOnlyAWaitingReceive(t *testing.T) {
	text := mustLookup(t, catalog(t), "hyperv.op_pair_end").Script
	for _, want := range []string{"Stop-OpPairAwait", "'not_waiting'", "'vm_arrived'", "Test-VmHereOrPlanned", "pair_ended", "Remove-HostHold", "entry = 'ended'"} {
		if !strings.Contains(text, want) {
			t.Errorf("op_pair_end carries no %s", want)
		}
	}
	fn := text[strings.Index(text, "function Stop-OpPairAwait"):]
	fn = fn[:strings.Index(fn, "\n}\n")]
	if strings.Contains(text, "$HvRunText = ") || strings.Contains(fn, "Remove-FileSafely") || strings.Contains(fn, "Remove-Item") {
		t.Error("op_pair_end starts the runner or deletes a file")
	}
}

// A finished export is deleted only from what it recorded, and never from a share; a path several operations left is one row.
func TestLeftoversExportAndDuplicates(t *testing.T) {
	b0, err := scriptFS.ReadFile("scripts/leftovers_delete.ps1")
	if err != nil {
		t.Fatal(err)
	}
	list := string(b0)
	for _, want := range []string{"return 'export_on_share'", "return 'export_unrecorded'", "return 'export_changed'", "function Add-LeftoverRow"} {
		if !strings.Contains(list, want) {
			t.Errorf("leftovers_delete lacks %s", want)
		}
	}
	b, err := json.Marshal(Leftover{Also: []LeftoverRef{{OpID: "a", OutputIndex: 1}}})
	if err != nil || !strings.Contains(string(b), `"also":[{"opId":"a","outputIndex":1}]`) {
		t.Errorf("also = %s, %v", b, err)
	}
}

// A removed or unreachable share must not hold up the list: a share is asked about once, without touching it, before anything on it
// is tested, and nothing on another computer's share is tested at all.
func TestLeftoversListDoesNotHangOnShares(t *testing.T) {
	b, err := scriptFS.ReadFile("scripts/leftovers_list.ps1")
	if err != nil {
		t.Fatal(err)
	}
	script := string(b)
	between := func(from, to string) string {
		_, rest, ok := strings.Cut(script, from)
		body, _, ok2 := strings.Cut(rest, to)
		if !ok || !ok2 {
			t.Fatalf("leftovers_list lacks %q ... %q", from, to)
		}
		return body
	}
	state := between("function Get-ShareState(", "function Get-LeftoverList(")
	for _, want := range []string{"Test-ThisComputer", "Get-SmbShare", "BeginConnect($fn_server, 445", "AsyncWaitHandle.WaitOne(3000)", "ContainsKey("} {
		if !strings.Contains(state, want) {
			t.Errorf("Get-ShareState lacks %s", want)
		}
	}
	if strings.Contains(state, "Test-Path") {
		t.Error("Get-ShareState tests a path on the share")
	}
	list := between("function Get-LeftoverList(", "function Remove-EmptyFoldersUnder(")
	outputs, exports, ok := strings.Cut(list, "@(Get-Exports)")
	if !ok {
		t.Fatal("the list has no exports loop")
	}
	for name, part := range map[string]string{"outputs": outputs, "exports": exports} {
		asked, touched := strings.Index(part, "Get-ShareState"), strings.Index(part, "Test-Path")
		if asked < 0 || touched < asked || !strings.Contains(part, "-eq 'gone') { continue }") {
			t.Errorf("%s: the share is not asked about before the path is tested", name)
		}
	}
	if !strings.Contains(outputs, "if ($fn_on -eq 'remote') {") || !strings.Contains(exports, "$fn_on -eq 'here' -and -not (Test-Path") {
		t.Error("a path on another computer's share is tested")
	}
}
