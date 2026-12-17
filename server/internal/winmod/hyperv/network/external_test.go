package network

import (
	"encoding/base64"
	"os"
	"regexp"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

const opID = "7d1f0a52-8a3e-4f43-9a55-3b2a9c1d0e11"

func externalNames() []string {
	return []string{"switch_external_create", "switch_external_set", "switch_external_remove"}
}

// WP-X: each external action is a tier 3 change (typed confirmation and step-up), found by ID, with its own permission, and opens a change
// of module hyperv_switch that a person keeps (no round trip, no preview). It starts no operation and holds no reboot.
func TestExternalActions(t *testing.T) {
	c := catalog(t)
	perm := map[string]rbac.Permission{
		"switch_external_create": rbac.PermHyperVManage, "switch_external_set": rbac.PermHyperVManage, "switch_external_remove": rbac.PermHyperVDestroy,
	}
	for _, name := range externalNames() {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Fatalf("no action %s", name)
		}
		if a.Permission != perm[name] || !a.Destructive || !a.NeedsConfirm() || !a.NeedsStepUp() || a.Wait != 2*time.Minute || !a.Changes {
			t.Errorf("%s is not tier 3: %+v", name, a)
		}
		if a.Operation != "" || a.Reserve != nil || a.Control != "" || a.NoHold || a.EndsVM || a.Registered {
			t.Errorf("%s starts an operation or a hold: it is a change, and the change record is the block", name)
		}
		if a.Change == nil || a.Change.Module != ChangeModule || a.Change.RoundTrip || a.Change.NeedPreview {
			t.Errorf("%s does not open a person-kept change of %s: %+v", name, ChangeModule, a.Change)
		}
		if a.Prepare == nil {
			t.Errorf("%s does not send the settled changes for the host to drop", name)
		}
		var op, win *winmod.Param
		for i, p := range a.Params {
			switch p.Name {
			case winmod.ParamOpID:
				op = &a.Params[i]
			case winmod.ParamWindow:
				win = &a.Params[i]
			}
		}
		if op == nil || !op.Required || op.Type != winmod.GUID {
			t.Errorf("%s has no required opId", name)
		}
		if win == nil || !win.Required || win.Type != winmod.Int || win.Min != 180 || win.Max != 300 {
			t.Errorf("%s: the window is required and 180 to 300 seconds: %+v", name, win)
		}
		if !strings.Contains(a.Script, "# @change") || !strings.Contains(a.Script, "Open-ExternalChange $id '"+name+"'") {
			t.Errorf("%s is not built as a change client", name)
		}
	}
	// The plain actions keep their tiers: no step-up on a create or a change, and they are not changes.
	for name, stepUp := range map[string]bool{"switch_create": false, "switch_set": false, "switch_remove": true} {
		a, _ := c.Lookup("hyperv." + name)
		if a.NeedsStepUp() != stepUp || a.Change != nil {
			t.Errorf("%s: step-up %v, change %v", name, a.NeedsStepUp(), a.Change)
		}
	}
	// A plain switch action still takes no external type.
	for _, p := range []string{`{"name":"a","switchType":"external"}`} {
		if validate(t, "switch_create", p) == nil {
			t.Errorf("switch_create took %s", p)
		}
	}
	if validate(t, "switch_set", `{"switchId":"`+swID+`","switchName":"a","switchType":"external"}`) == nil {
		t.Error("switch_set took external")
	}
}

// The request: the window is 180 to 300 seconds and required, the change is named, everything is found by ID, and a request that changes
// nothing, or that both binds an adapter and lets go of it, is refused before a job exists.
func TestExternalParameters(t *testing.T) {
	const nic = "5a2f0c3e-7b1d-4c58-8f19-6a9b0e1d2c3f"
	base := `"opId":"` + opID + `","windowSeconds":180`
	ok := map[string][]string{
		"switch_external_create": {`{"name":"Ext","adapterId":"` + nic + `",` + base + `}`, `{"name":"Ext","adapterId":"` + nic + `","notes":"x","opId":"` + opID + `","windowSeconds":300}`},
		"switch_external_set": {
			`{"switchId":"` + swID + `","switchName":"Ext","newName":"Ext2",` + base + `}`,
			`{"switchId":"` + swID + `","switchName":"Ext","adapterId":"` + nic + `",` + base + `}`,
			`{"switchId":"` + swID + `","switchName":"Ext","switchType":"internal",` + base + `}`,
		},
		"switch_external_remove": {`{"switchId":"` + swID + `","switchName":"Ext",` + base + `}`},
	}
	for name, good := range ok {
		for _, p := range good {
			if err := validate(t, name, p); err != nil {
				t.Errorf("%s refused %s: %v", name, p, err)
			}
		}
	}
	bad := map[string][]string{
		"switch_external_create": {
			`{"name":"Ext","adapterId":"` + nic + `","opId":"` + opID + `"}`,                      // no window
			`{"name":"Ext","adapterId":"` + nic + `","opId":"` + opID + `","windowSeconds":179}`,  // under 180
			`{"name":"Ext","adapterId":"` + nic + `","opId":"` + opID + `","windowSeconds":301}`,  // over 300
			`{"name":"Ext","adapterId":"` + nic + `","opId":"` + opID + `","windowSeconds":1800}`, // the server's own maximum is not reachable here
			`{"name":"Ext","adapterId":"` + nic + `","windowSeconds":180}`,                        // no opId
			`{"name":"Ext","opId":"` + opID + `","windowSeconds":180}`,                            // no adapter
			`{"name":"Ext","adapterId":"Ethernet 2","opId":"` + opID + `","windowSeconds":180}`,   // an adapter by name
			`{"name":"Ext","adapterId":"*","opId":"` + opID + `","windowSeconds":180}`,            // or by pattern
			`{"name":"*","adapterId":"` + nic + `","opId":"` + opID + `","windowSeconds":180}`,    // a name that is a pattern
			`{"name":"Ext","adapterId":"` + nic + `",` + base + `,"allowManagementOS":false}`,     // the sharing is not asked for: it is always on
			`{"name":"Ext","adapterId":"` + nic + `",` + base + `,"switchType":"external"}`,
		},
		"switch_external_set": {
			`{"switchId":"` + swID + `","switchName":"Ext",` + base + `}`,                                                  // nothing to change
			`{"switchId":"` + swID + `","switchName":"Ext","adapterId":"` + nic + `","switchType":"private",` + base + `}`, // both
			`{"switchId":"` + swID + `","switchName":"Ext","switchType":"external",` + base + `}`,
			`{"switchName":"Ext","newName":"x",` + base + `}`, // no ID
			`{"switchId":"Ext","switchName":"Ext","newName":"x",` + base + `}`,
		},
		"switch_external_remove": {
			`{"switchId":"` + swID + `",` + base + `}`,
			`{"switchName":"Ext",` + base + `}`,
			`{"switchId":"` + swID + `","switchName":"Ext","opId":"` + opID + `","windowSeconds":60}`,
		},
	}
	for name, list := range bad {
		for _, p := range list {
			if validate(t, name, p) == nil {
				t.Errorf("%s took %s", name, p)
			}
		}
	}
}

// What a script does after the runner constants: the body, which is what the person's request decides.
func externalBody(t *testing.T, name string) string {
	t.Helper()
	s := script(t, name)
	i := strings.LastIndex(s, "$ChangeRunSha = '")
	if i < 0 {
		t.Fatalf("%s carries no change runner", name)
	}
	return s[i:]
}

// ADR-0099 failure-safety rules 3 and 4 for WP-X: every refusal comes before the way back is armed, the way back is armed before the first
// cmdlet that changes the switch, and the script only reads the host's own state before that.
func TestExternalScriptsArmBeforeTheySwitch(t *testing.T) {
	change := regexp.MustCompile(`Hyper-V\\(New|Set|Remove|Rename)-VMSwitch`)
	for _, name := range externalNames() {
		body := externalBody(t, name)
		open := strings.Index(body, "Open-ExternalChange $id")
		if open < 0 || strings.Count(body, "Open-ExternalChange $id") != 1 {
			t.Fatalf("%s must arm exactly once", name)
		}
		if loc := change.FindStringIndex(body); loc == nil || loc[0] < open {
			t.Errorf("%s changes the switch before the way back is armed (%v, armed at %d)", name, loc, open)
		}
		if i := strings.Index(body, "Assert-ExternalSafe $facts"); i < 0 || i > open {
			t.Errorf("%s: the preflight (%d) must come before the arming (%d)", name, i, open)
		}
		if i := strings.Index(body, "Get-ExternalFacts"); i < 0 || i > strings.Index(body, "Assert-ExternalSafe") {
			t.Errorf("%s asks the host nothing before it refuses", name)
		}
		// everything after the arming that can fail puts the change back at once, never waits for the deadline, and never keeps it
		if !strings.Contains(body, "Stop-ExternalFailed $id") || strings.Contains(body, "Invoke-ChangeKeep") || strings.Contains(body, "Invoke-ChangeRevertNow") {
			t.Errorf("%s: the keep belongs to the keep job; a failure goes through Stop-ExternalFailed", name)
		}
		if !strings.Contains(body, "Test-HostReaches $facts.peers") {
			t.Errorf("%s does not check that the host still reaches its server", name)
		}
		// found by ID, not by name
		if !strings.Contains(body, "Get-TargetSwitch") && name != "switch_external_create" {
			t.Errorf("%s does not find its switch by ID", name)
		}
		// the only cmdlets that bind or share are on the switch itself, by the adapter's description (from its GUID), never a name
		if strings.Contains(body, "-NetAdapterName") || strings.Contains(body, "Get-VMSwitch -Name") || strings.Contains(body, "-ManagementOS $false") {
			t.Errorf("%s names an adapter or a switch by name, or unshares the host", name)
		}
	}
	// the helper file: arming first, then the saved state; a failed arm refuses and says nothing was changed
	ext, err := os.ReadFile("src/external.txt")
	if err != nil {
		t.Fatal(err)
	}
	text := string(ext)
	fn := text[strings.Index(text, "function Open-ExternalChange"):]
	fn = fn[:strings.Index(fn, "\n}\n")]
	for _, want := range []string{"Install-ChangeRevert $OpId 'hyperv' $Action $Window $Saved @('vmms')", "'revert_pending'", "'revert_unavailable'", "Nothing was changed"} {
		if !strings.Contains(fn, want) {
			t.Errorf("Open-ExternalChange lacks %s", want)
		}
	}
}

// The preflight refuses, in this order and each with its own code, what would cut the host off: a cluster node, a teamed adapter, a VLAN or
// DHCP management address, a switch the host does not share, and a host reached over the adapter that moves. A rename or a note cannot
// move the host's route, so those refusals apply to it only where they must (a cluster node, a team).
func TestExternalPreflightRefusals(t *testing.T) {
	ext, err := os.ReadFile("src/external.txt")
	if err != nil {
		t.Fatal(err)
	}
	text := string(ext)
	fn := text[strings.Index(text, "function Assert-ExternalSafe"):]
	fn = fn[:strings.Index(fn, "\n}\n")]
	last := -1
	for _, code := range []string{"clustered_host", "nic_teamed", "management_vlan", "management_dhcp", "management_os_off", "reach_unknown", "reached_over_nic"} {
		i := strings.Index(fn, "'"+code+"'")
		if i < 0 {
			t.Errorf("the preflight has no refusal %s", code)
			continue
		}
		if i < last {
			t.Errorf("%s is out of order", code)
		}
		last = i
	}
	if i, j := strings.Index(fn, "if (-not $Network) { return }"), strings.Index(fn, "'management_vlan'"); i < 0 || i > j || i < strings.Index(fn, "'nic_teamed'") {
		t.Error("a change that moves no adapter is refused only for a cluster node or a team")
	}
	// A request is refused unless the sharing with the host stays on: no script switches it off, and a create turns it on.
	for _, name := range externalNames() {
		if strings.Contains(script(t, name), "AllowManagementOS $false") {
			t.Errorf("%s turns the sharing with the host off", name)
		}
	}
	if !strings.Contains(externalBody(t, "switch_external_create"), "-AllowManagementOS $true") {
		t.Error("a created external switch is shared with the host")
	}
	// The unreadable is refused: no server address found means no proof, so the change is not made.
	if !strings.Contains(fn, "@($Facts.peers).Count -eq 0") {
		t.Error("a computer that cannot say how it reaches its server is not changed")
	}
}

// The way back: read the switch back by its ID AND by the adapter it holds (a switch that is half bound, renamed, or made again after a
// removal), put the type, the adapter, the sharing, the name and the notes back, check each one, and answer {ok, errors} to the runner.
func TestExternalRestoreReadsBackByIDAndByAdapter(t *testing.T) {
	ext, err := os.ReadFile("src/external.txt")
	if err != nil {
		t.Fatal(err)
	}
	text := string(ext)
	section := func(name string) string {
		i := strings.Index(text, "function "+name)
		if i < 0 {
			t.Fatalf("no function %s", name)
		}
		fn := text[i:]
		return fn[:strings.Index(fn, "\n}\n")]
	}
	exist := section("Restore-ExternalExisting")
	for _, want := range []string{
		"Hyper-V\\Get-VMSwitch -Id ([guid]$id)", // by ID
		"Get-SwitchesOnNic $desc",               // by adapter
		"Hyper-V\\New-VMSwitch -Name ([string]$before.name) -NetAdapterInterfaceDescription $desc", // a removed switch is made again
		"Hyper-V\\Rename-VMSwitch", // a rename is undone
		"Hyper-V\\Set-VMSwitch -VMSwitch $sw -NetAdapterInterfaceDescription $desc", // a half-bound switch is bound again
		"Hyper-V\\Set-VMSwitch -VMSwitch $sw -SwitchType $want",                     // a conversion is undone
		"is also held by switch", // a second holder of the adapter is an error
		"$errors +=",
	} {
		if !strings.Contains(exist, want) {
			t.Errorf("Restore-ExternalExisting lacks %q", want)
		}
	}
	create := section("Restore-ExternalCreate")
	for _, want := range []string{"createdId", "existingIds", "Test-SwitchOnNic $sw $d", "$newName", "Hyper-V\\Remove-VMSwitch", "is still there after the restore"} {
		if !strings.Contains(create, want) {
			t.Errorf("Restore-ExternalCreate lacks %q", want)
		}
	}
	// the runner makes the restore once and a revert_failed is final, so the restore itself looks again until its read-back is clean
	if wrap := section("Restore-ChangeState"); !strings.Contains(wrap, "Invoke-ExternalRestore") {
		t.Error("Restore-ChangeState does not retry")
	}
	if loop := section("Invoke-ExternalRestore"); !strings.Contains(loop, "while ($true)") || !strings.Contains(loop, "Start-Sleep -Seconds $Pause") || !strings.Contains(loop, "AddSeconds($Seconds)") {
		t.Error("the restore is not a bounded loop with a pause")
	}
	if strings.Contains(exist, "$onNic") {
		t.Error("the restore adopts a switch by its adapter")
	}
	top := section("Restore-ExternalOnce")
	for _, want := range []string{"Import-HyperV", "Restore-ExternalCreate", "Restore-ExternalExisting", "Restore-ExternalAddresses", "ok = (@($errors).Count -eq 0)", "catch"} {
		if !strings.Contains(top, want) {
			t.Errorf("Restore-ExternalOnce lacks %q", want)
		}
	}
	probe := section("Test-ChangeProbe")
	for _, want := range []string{"'external_switch'", "Hyper-V\\Get-VMSwitch -Id", "Find-NicByGuid", "Test-HostReaches", "return $false"} {
		if !strings.Contains(probe, want) {
			t.Errorf("Test-ChangeProbe lacks %q", want)
		}
	}
	// the restore never keeps, and no function of the helper file writes the change's state: that is hostrun's alone
	for _, bad := range []string{"Invoke-ChangeKeep", "Set-Prop $e 'state'", "-AsJob"} {
		if strings.Contains(text, bad) {
			t.Errorf("external.txt contains %s", bad)
		}
	}
}

// The runner file the SYSTEM task runs is what src/ builds, and each script carries its text and SHA-256 (the arming checks the SHA-256
// against the file it writes, and the task's command checks it again before the file runs).
func TestChangeRunnerIsPinnedInTheScripts(t *testing.T) {
	run, err := os.ReadFile("revert/network-revert.txt")
	if err != nil {
		t.Fatal(err)
	}
	text := string(run)
	if strings.Contains(text, "\r") {
		t.Error("the runner has a carriage return")
	}
	for _, want := range []string{"function Restore-ChangeState", "function Test-ChangeProbe", "function Install-ChangeRevert", "function Invoke-ChangeKeep",
		"function Invoke-ChangeRunner", "function Restore-ExternalExisting"} {
		if !strings.Contains(text, want) {
			t.Errorf("the runner lacks %s", want)
		}
	}
	if !strings.HasSuffix(strings.TrimSpace(text), "Invoke-ChangeRunner $ChangeOpId") {
		t.Error("the runner does not end with Invoke-ChangeRunner $ChangeOpId")
	}
	// It must not answer or end the process on a refusal: those two stand in for hvlib's.
	if i, j := strings.LastIndex(text, "function Stop-With($code, $message) { throw"), strings.Index(text, "Invoke-ChangeRunner $ChangeOpId"); i < 0 || i > j {
		t.Error("the runner's Stop-With must throw, after the library's own")
	}
	sha := agentproto.HashScript(text)
	for _, name := range externalNames() {
		s := script(t, name)
		m := regexp.MustCompile(`\$ChangeRunText = \[System\.Text\.Encoding\]::UTF8\.GetString\(\[Convert\]::FromBase64String\('([^']+)'\)\)\n\$ChangeRunSha = '([0-9a-f]{64})'`).FindStringSubmatch(s)
		if m == nil {
			t.Fatalf("%s: no runner constants", name)
		}
		got, err := base64.StdEncoding.DecodeString(m[1])
		if err != nil || string(got) != text {
			t.Errorf("%s carries another runner than revert/network-revert.txt", name)
		}
		if m[2] != sha {
			t.Errorf("%s: the runner's SHA-256 is %s, want %s", name, m[2], sha)
		}
	}
	// Only the three external scripts carry change code.
	for _, a := range Actions() {
		if !IsExternal(a.Name) && strings.Contains(a.Script, "ChangeRunText") {
			t.Errorf("%s carries the change runner", a.Name)
		}
	}
}

// The window is 180 to 300 seconds in the request, in the script and on the host, and nothing the server sends can lengthen it.
func TestExternalWindowIsHeldOnTheHost(t *testing.T) {
	if WindowMin != 180 || WindowMax != 300 {
		t.Fatalf("the window is %d to %d", WindowMin, WindowMax)
	}
	s := script(t, "switch_external_create")
	if !strings.Contains(s, "$n -lt 180 -or $fn_n -gt 300") && !strings.Contains(s, "-lt 180 -or") {
		t.Error("the script does not hold the window itself")
	}
	if !strings.Contains(s, "-gt 300") {
		t.Error("the script does not refuse a window over 300 seconds")
	}
	for _, name := range externalNames() {
		b := externalBody(t, name)
		if !strings.Contains(b, "$window = Get-ExternalWindow ([int]$p.windowSeconds)") {
			t.Errorf("%s does not take its window through Get-ExternalWindow", name)
		}
	}
	// no keep extends it: nothing in the scripts or the module sets a longer deadline, and the keep job is hostrun's Invoke-ChangeKeep
	// (taken only while the record is armed and not due).
	if strings.Contains(script(t, "switch_external_set"), "Set-Prop $e.revert 'deadlineUtc'") {
		t.Error("a script changes the deadline")
	}
}

// The device-change gate: an open change blocks every switch and adapter write, and the three external actions are among them.
func TestWriteActionsAreRegisteredForTheGate(t *testing.T) {
	got := WriteActions()
	for _, name := range []string{"hyperv.switch_create", "hyperv.switch_set", "hyperv.switch_remove", "hyperv.vm_nic_add", "hyperv.vm_nic_remove", "hyperv.vm_nic_set",
		ActionExternalCreate, ActionExternalSet, ActionExternalRemove} {
		if !slices.Contains(got, name) {
			t.Errorf("%s is not a registered write", name)
		}
	}
	if slices.Contains(got, "hyperv.switch_list") || len(got) != 9 {
		t.Errorf("writes: %v", got)
	}
}

// The guard never fails open: a host adapter is found by its device and a miss is a refusal; a route that cannot be read is a refusal.
func TestExternalGuardFailsClosed(t *testing.T) {
	ext, err := os.ReadFile("src/external.txt")
	if err != nil {
		t.Fatal(err)
	}
	text := string(ext)
	find := text[strings.Index(text, "function Find-HostNic"):]
	find = find[:strings.Index(find, "\n}\n")]
	if !strings.Contains(find, "'DeviceId'") || !strings.Contains(find, "'InterfaceGuid'") {
		t.Error("a host adapter is not found by its device GUID")
	}
	safe := text[strings.Index(text, "function Assert-ExternalSafe"):]
	safe = safe[:strings.Index(safe, "\n}\n")]
	for _, want := range []string{"@($Facts.reach).Count -eq 0", "[int]$Facts.unresolved -gt 0"} {
		i := strings.Index(safe, want)
		if i < 0 || !strings.Contains(safe[i:], "'reach_unknown'") {
			t.Errorf("the preflight does not refuse on %s", want)
		}
	}
}
