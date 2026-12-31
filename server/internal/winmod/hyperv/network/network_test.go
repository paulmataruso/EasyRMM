package network

import (
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
)

const (
	vmID  = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	swID  = "0f6c1b0a-5d0e-4a4e-9a8e-1f2d3c4b5a69"
	nicID = "5a2f0c3e-7b1d-4c58-8f19-6a9b0e1d2c3f"
)

// The package's catalog needs the foundation's: its drops name the foundation's reads.
func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(core.Actions(), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// ADR-0099 section 4 and brief 5: tier, permission, timeout, wait, subject, drops and guard of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm            rbac.Permission
		timeout         int
		wait            time.Duration
		confirm, stepUp bool
		subject         string
		read, guarded   bool
	}
	const m = time.Minute
	want := map[string]row{
		"switch_list":   {rbac.PermHyperVView, 60, 0, false, false, "", true, false},
		"switch_create": {rbac.PermHyperVManage, 120, 5 * m, false, false, "", false, false},
		"switch_set":    {rbac.PermHyperVManage, 120, 5 * m, true, false, "switchName", false, false},
		"switch_remove": {rbac.PermHyperVDestroy, 120, 2 * m, true, true, "switchName", false, false},
		"vm_nic_add":    {rbac.PermHyperVManage, 120, 5 * m, true, false, "vmName", false, true},
		"vm_nic_remove": {rbac.PermHyperVManage, 120, 5 * m, true, false, "vmName", false, true},
		"vm_nic_set":    {rbac.PermHyperVManage, 120, 5 * m, true, false, "vmName", false, true},
		// WP-X: tier 3 (typed confirmation and step-up), each an armed change; see TestExternalActions for the change itself.
		"switch_external_create": {rbac.PermHyperVManage, 240, 2 * m, true, true, "name", false, false},
		"switch_external_set":    {rbac.PermHyperVManage, 240, 2 * m, true, true, "switchName", false, false},
		"switch_external_remove": {rbac.PermHyperVDestroy, 240, 2 * m, true, true, "switchName", false, false},
	}
	c := catalog(t)
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.Wait != w.wait || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() != w.stepUp || a.Subject != w.subject {
			t.Errorf("%s: %+v", name, a)
		}
		if a.Changes == w.read || a.IsNative() || a.Sensitive || (a.Guard != nil) != w.guarded {
			t.Errorf("%s: changes=%v native=%v sensitive=%v guard=%v", name, a.Changes, a.IsNative(), a.Sensitive, a.Guard != nil)
		}
		// No action here starts an operation: single calls, found by ID, no reservation, no deletion of files. Only the external switch
		// actions take an opId: it names the change they arm, not an operation.
		if a.Operation != "" || a.Reserve != nil || a.Registered || a.EndsVM || a.Control != "" {
			t.Errorf("%s is not a single call: operation %q", name, a.Operation)
		}
		for _, p := range a.Params {
			if p.Name == "opId" && !IsExternal(a.Name) {
				t.Errorf("%s takes an opId", name)
			}
		}
	}
	if len(Actions()) != len(want) {
		t.Errorf("%d actions, want %d", len(Actions()), len(want))
	}
	list, _ := c.Lookup("hyperv.switch_list")
	if list.Freshness == 0 || list.Schedule != 0 || list.CountField != "switches" {
		t.Errorf("switch_list keeps state wrongly: %+v", list)
	}
}

// A change drops the switch list, the VM and the VM list; never the inventory or the status (the cluster guard and the alerts read them).
func TestDrops(t *testing.T) {
	for _, a := range Actions() {
		if !a.Changes {
			continue
		}
		got := strings.Join(a.Invalidates, ",")
		if got != "hyperv.switch_list,hyperv.vm_get,hyperv.vm_list" {
			t.Errorf("%s drops %s", a.Name, got)
		}
		if strings.Join(a.AuditFromResult, ",") != "old,new" {
			t.Errorf("%s audits %v", a.Name, a.AuditFromResult)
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

func validate(t *testing.T, name, params string) error {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	_, err := a.Validate(json.RawMessage(params))
	return err
}

// A switch, a VM and an adapter are found by ID: a name or a pattern in their place is refused before a job exists. A new name that a
// cmdlet could read as a wildcard or a path is refused too.
func TestParametersFindByIDAndRefuseWildcards(t *testing.T) {
	for _, bad := range []string{
		`{}`, `{"name":"a"}`, `{"name":"*","switchType":"private"}`, `{"name":"a?","switchType":"private"}`, `{"name":"a[b]","switchType":"private"}`,
		`{"name":" a","switchType":"private"}`, `{"name":"a\\b","switchType":"private"}`, `{"name":"a","switchType":"external"}`,
		`{"name":"a","switchType":"private","notes":"` + strings.Repeat("x", 257) + `"}`, `{"name":"a","switchType":"private","extra":1}`,
	} {
		if validate(t, "switch_create", bad) == nil {
			t.Errorf("switch_create took %s", bad)
		}
	}
	if err := validate(t, "switch_create", `{"name":"Lab 1","switchType":"internal","notes":"for the lab"}`); err != nil {
		t.Error(err)
	}
	for _, name := range []string{"switch_set", "switch_remove"} {
		for _, bad := range []string{`{}`, `{"switchId":"*","switchName":"a"}`, `{"switchId":"Lab","switchName":"Lab"}`, `{"switchId":"` + swID + `"}`} {
			if validate(t, name, bad) == nil {
				t.Errorf("%s took %s", name, bad)
			}
		}
	}
	for _, bad := range []string{`{"switchId":"` + swID + `","switchName":"a"}`, `{"switchId":"` + swID + `","switchName":"a","newName":"*"}`,
		`{"switchId":"` + swID + `","switchName":"a","newName":"x","switchType":"external"}`} {
		if validate(t, "switch_set", bad) == nil {
			t.Errorf("switch_set took %s", bad)
		}
	}
	for _, ok := range []string{`{"switchId":"` + swID + `","switchName":"a","newName":"b"}`, `{"switchId":"` + swID + `","switchName":"a","notes":""}`,
		`{"switchId":"` + swID + `","switchName":"a","switchType":"private"}`} {
		if err := validate(t, "switch_set", ok); err != nil {
			t.Errorf("switch_set refused %s: %v", ok, err)
		}
	}
	if err := validate(t, "switch_remove", `{"switchId":"`+swID+`","switchName":"a"}`); err != nil {
		t.Error(err)
	}
	vm := `"vmId":"` + vmID + `","vmName":"hv-guest-1"`
	for _, name := range []string{"vm_nic_add", "vm_nic_remove", "vm_nic_set"} {
		for _, bad := range []string{`{}`, `{"vmId":"hv-guest-1","vmName":"x"}`, `{"vmId":"*","vmName":"x"}`, `{"vmId":"` + vmID + `"}`, `{` + vm + `,"adapterId":"Network Adapter"}`} {
			if validate(t, name, bad) == nil {
				t.Errorf("%s took %s", name, bad)
			}
		}
	}
	for _, bad := range []string{`{` + vm + `,"switchId":"Lab"}`, `{` + vm + `,"adapterName":"a*"}`, `{` + vm + `,"adapterName":"a?b"}`} {
		if validate(t, "vm_nic_add", bad) == nil {
			t.Errorf("vm_nic_add took %s", bad)
		}
	}
	for _, ok := range []string{`{` + vm + `}`, `{` + vm + `,"switchId":"` + swID + `","adapterName":"Backup"}`} {
		if err := validate(t, "vm_nic_add", ok); err != nil {
			t.Errorf("vm_nic_add refused %s: %v", ok, err)
		}
	}
	if err := validate(t, "vm_nic_remove", `{`+vm+`,"adapterId":"`+nicID+`"}`); err != nil {
		t.Error(err)
	}
}

// The adapter's bounds: a VLAN number is 1 to 4094 and needs an access VLAN; a static address needs its address and the address needs a
// static mode; connecting and disconnecting are not asked together; nothing to change is a bad request.
func TestAdapterChangeBounds(t *testing.T) {
	base := `"vmId":"` + vmID + `","vmName":"hv-guest-1","adapterId":"` + nicID + `"`
	bad := []string{
		`{` + base + `}`,
		`{` + base + `,"vlanMode":"access"}`,
		`{` + base + `,"vlanMode":"access","vlanId":0}`,
		`{` + base + `,"vlanMode":"access","vlanId":4095}`,
		`{` + base + `,"vlanMode":"untagged","vlanId":10}`,
		`{` + base + `,"vlanId":10}`,
		`{` + base + `,"vlanMode":"trunk"}`,
		`{` + base + `,"macMode":"static"}`,
		`{` + base + `,"macMode":"dynamic","mac":"00:15:5d:01:02:03"}`,
		`{` + base + `,"switchId":"` + swID + `","disconnect":true}`,
		`{` + base + `,"macMode":"static","mac":"zz:15:5d:01:02:03"}`,
		`{` + base + `,"macMode":"static","mac":"01:15:5d:01:02:03"}`,
		`{` + base + `,"macMode":"static","mac":"00:00:00:00:00:00"}`,
		`{` + base + `,"macMode":"static","mac":"00:15:5d:01:02"}`,
		`{` + base + `,"macSpoofing":"on"}`,
		`{` + base + `,"disconnect":false}`,
	}
	for _, b := range bad {
		if validate(t, "vm_nic_set", b) == nil {
			t.Errorf("vm_nic_set took %s", b)
		}
	}
	for _, ok := range []string{
		`{` + base + `,"vlanMode":"access","vlanId":4094}`,
		`{` + base + `,"vlanMode":"access","vlanId":1}`,
		`{` + base + `,"vlanMode":"untagged"}`,
		`{` + base + `,"macMode":"static","mac":"00:15:5D:01:02:03"}`,
		`{` + base + `,"macMode":"static","mac":"00-15-5d-01-02-03"}`,
		`{` + base + `,"macMode":"static","mac":"00155d010203"}`,
		`{` + base + `,"macMode":"dynamic"}`,
		`{` + base + `,"switchId":"` + swID + `"}`,
		`{` + base + `,"disconnect":true}`,
		`{` + base + `,"macSpoofing":true,"dhcpGuard":false,"routerGuard":true}`,
	} {
		if err := validate(t, "vm_nic_set", ok); err != nil {
			t.Errorf("vm_nic_set refused %s: %v", ok, err)
		}
	}
}

func TestCheckMAC(t *testing.T) {
	for _, ok := range []string{"00:15:5D:01:02:03", "00-15-5d-01-02-03", "00155d010203", "02:00:00:00:00:01", "FE:FF:FF:FF:FF:FE"} {
		if msg := CheckMAC(ok); msg != "" {
			t.Errorf("%s: %s", ok, msg)
		}
	}
	for _, bad := range []string{"", "00:15:5D:01:02", "00:15:5D:01:02:03:04", "00:15:5D:01:02:0G", "01:00:5E:00:00:01", "03:15:5D:01:02:03", "00:00:00:00:00:00", "ff:ff:ff:ff:ff:ff"} {
		if CheckMAC(bad) == "" {
			t.Errorf("%q was accepted", bad)
		}
	}
}

// The typed confirmation is the framework's "hyperv.<action>:<subject>", the subject being the switch's or the VM's name.
func TestConfirmations(t *testing.T) {
	c := catalog(t)
	set, _ := c.Lookup("hyperv.switch_set")
	ck, err := set.Validate(json.RawMessage(`{"switchId":"` + swID + `","switchName":"Lab 1","notes":"x"}`))
	if err != nil || ck.Subject != "Lab 1" || set.ConfirmText(ck.Subject) != "hyperv.switch_set:Lab 1" {
		t.Errorf("switch_set: %v %+v", err, ck)
	}
	nic, _ := c.Lookup("hyperv.vm_nic_add")
	ck, err = nic.Validate(json.RawMessage(`{"vmId":"` + vmID + `","vmName":"hv-guest-1"}`))
	if err != nil || nic.ConfirmText(ck.Subject) != "hyperv.vm_nic_add:hv-guest-1" {
		t.Errorf("vm_nic_add: %v %+v", err, ck)
	}
	rm, _ := c.Lookup("hyperv.switch_remove")
	if !rm.Destructive || !rm.NeedsStepUp() || rm.Permission != rbac.PermHyperVDestroy {
		t.Errorf("switch_remove is not a destroying change: %+v", rm)
	}
	create, _ := c.Lookup("hyperv.switch_create")
	if create.NeedsConfirm() {
		t.Error("switch_create asks for a typed confirmation")
	}
}

func TestInvalidFieldsOfAnEmptyChange(t *testing.T) {
	err := validate(t, "vm_nic_set", `{"vmId":"`+vmID+`","vmName":"a","adapterId":"`+nicID+`"}`)
	if e, ok := apperr.As(err); !ok || e.Fields["params.switchId"] == "" {
		t.Errorf("%v", err)
	}
}

// "Protected network" and the switch are the changes a clustered VM's adapter takes.
func TestClusterNicOnly(t *testing.T) {
	a, _ := catalog(t).Lookup("hyperv.vm_nic_set")
	look := func(string, time.Duration) (json.RawMessage, bool) {
		return json.RawMessage(`{"total":1,"truncated":false,"vms":[{"id":"` + vmID + `","name":"a","state":"running","clustered":true}]}`), true
	}
	if err := a.Guard(look, map[string]any{"vmId": vmID, "clusterMonitored": false}); err != nil {
		t.Errorf("alone: %v", err)
	}
	for _, p := range []map[string]any{{"vmId": vmID, "switchId": vmID}, {"vmId": vmID, "switchId": vmID, "clusterMonitored": true}} {
		if err := a.Guard(look, p); err != nil {
			t.Errorf("%v: %v", p, err)
		}
	}
	for _, other := range []string{"disconnect", "vlanMode", "vlanId", "macMode", "mac", "macSpoofing", "dhcpGuard", "routerGuard"} {
		p := map[string]any{"vmId": vmID, "clusterMonitored": false, other: true}
		if e, ok := apperr.As(a.Guard(look, p)); !ok || e.Code != "clustered_vm" {
			t.Errorf("with %s: allowed", other)
		}
	}
	if ClusterNicOnly("hyperv.vm_nic_add", map[string]any{"clusterMonitored": false}) {
		t.Error("another action")
	}
	if !a.Gated {
		t.Error("the server does not look at a switch change")
	}
	if err := validate(t, "vm_nic_set", `{"vmId":"`+vmID+`","vmName":"a","adapterId":"`+nicID+`","clusterMonitored":false}`); err != nil {
		t.Errorf("a change of it alone: %v", err)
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
	for _, name := range []string{"vm_nic_add", "vm_nic_remove", "vm_nic_set"} {
		a, _ := catalog(t).Lookup("hyperv." + name)
		err := a.Guard(inv(true), map[string]any{"vmId": vmID})
		if e, ok := apperr.As(err); !ok || e.Code != "clustered_vm" {
			t.Errorf("%s: %v", name, err)
		}
		if err := a.Guard(inv(false), map[string]any{"vmId": vmID}); err != nil {
			t.Errorf("%s refused a VM that is not clustered: %v", name, err)
		}
	}
}

const (
	row = `{"id":"` + vmID + `","name":"a","state":"running","generation":2,"version":"12.0","cpuCount":2,"cpuUsage":0,"memoryAssigned":0,"memoryDemand":0,"memoryStartup":1,"dynamicMemory":false,"uptimeSeconds":0,"heartbeat":"","replicationHealth":"","clustered":false,"incomplete":false,"busy":false,"biosSerial":"","macs":[]}`
	sw  = `{"id":"` + swID + `","name":"Lab","type":"private","boundAdapter":"","allowManagementOS":false,"vmCount":0,"notes":"","embeddedTeaming":false}`
	nic = `{"id":"` + nicID + `","name":"Network Adapter","switchId":"` + swID + `","switchName":"Lab","connected":true,"mac":"00:15:5d:01:02:03","dynamicMac":true,"vlanMode":"untagged","vlanId":0,"macSpoofing":false,"dhcpGuard":false,"routerGuard":false}`
)

func TestResultsAreStrict(t *testing.T) {
	c := catalog(t)
	ok := map[string]string{
		"switch_list":   `{"switches":[` + sw + `],"adapters":[{"id":"` + swID + `","name":"Ethernet","description":"Intel","linkState":"up"}],"clusterNode":false}`,
		"switch_create": `{"done":true,"switch":` + sw + `,"clusterNode":true,"old":null,"new":"{\"name\":\"Lab\"}"}`,
		"switch_set":    `{"done":true,"switch":` + sw + `,"old":"{}","new":"{}"}`,
		"switch_remove": `{"done":true,"old":"{}","new":null}`,
		"vm_nic_add":    `{"done":true,"row":` + row + `,"old":null,"new":"{}","adapter":` + nic + `}`,
		"vm_nic_remove": `{"done":true,"row":` + row + `,"old":"{}","new":null}`,
		"vm_nic_set":    `{"done":true,"row":` + row + `,"old":"{}","new":"{}","adapter":` + nic + `}`,
	}
	for name, data := range ok {
		a, _ := c.Lookup("hyperv." + name)
		res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`)
		if err != nil || !res.OK {
			t.Errorf("%s: %v", name, err)
			continue
		}
		if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + strings.Replace(data, "{", `{"extra":1,`, 1) + `,"error":null}`); err == nil {
			t.Errorf("%s took a field it does not declare", name)
		}
	}
	list, _ := c.Lookup("hyperv.switch_list")
	res, _ := list.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + ok["switch_list"] + `,"error":null}`)
	if res.Count != 1 {
		t.Errorf("switch_list counts %d switches", res.Count)
	}
}

func TestSampleOutputs(t *testing.T) {
	a, _ := catalog(t).Lookup("hyperv.switch_list")
	raw, err := os.ReadFile("testdata/sample/hyperv.switch_list.txt")
	if err != nil {
		t.Fatal(err)
	}
	res, err := a.ParseResult(string(raw))
	if err != nil || !res.OK || res.Count != 3 {
		t.Fatalf("%v %+v", err, res)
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

// The brief's guard against cutting the host off: the seven plain actions never create, bind, unbind or re-share an External switch,
// and carry no change code. Only the three external actions (hostrun change clients, see TestExternalScriptsArmBeforeTheySwitch) may
// name an adapter, the sharing with the host or the External type.
func TestNothingTouchesAnExternalSwitchOrTheHostsAdapters(t *testing.T) {
	for _, a := range Actions() {
		if IsExternal(a.Name) {
			continue
		}
		for _, bad := range []string{"-NetAdapterName", "-NetAdapterInterfaceDescription", "-AllowManagementOS", "-EnableEmbeddedTeaming", "Add-VMSwitchTeamMember",
			"Remove-VMSwitchTeamMember", "VMNetworkAdapter -ManagementOS", "-SwitchType External", "'External'",
			"Install-ChangeRevert", "Invoke-ChangeKeep", "Open-ExternalChange", "Restore-ChangeState"} {
			if strings.Contains(a.Script, bad) {
				t.Errorf("%s contains %s", a.Name, bad)
			}
		}
	}
	// The type a create or a change takes is private or internal, spelled out; a request for another is refused by the script as well.
	for _, name := range []string{"switch_create", "switch_set"} {
		s := script(t, name)
		for _, want := range []string{"$type = 'Internal'", "$type = 'Private'", "'invalid_params'"} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %s", name, want)
			}
		}
	}
	// A change or removal of an external switch by a plain action is refused before any cmdlet changes anything, and the refusal names
	// the action that can put the change back.
	for name, code := range map[string]string{"switch_set": "external_type_change", "switch_remove": "external_switch"} {
		s := script(t, name)
		body := s[strings.LastIndex(s, "try {"):]
		refuse, change := strings.Index(body, "'"+code+"'"), strings.Index(body, "Hyper-V\\")
		first := strings.Index(body, "Hyper-V\\Set-VMSwitch")
		if name == "switch_remove" {
			first = strings.Index(body, "Hyper-V\\Remove-VMSwitch")
		}
		if refuse < 0 || first < 0 || refuse > first || change < 0 {
			t.Errorf("%s: the refusal (%d) must come before the change (%d)", name, refuse, first)
		}
		if !strings.Contains(body, "own action") {
			t.Errorf("%s: the refusal does not name the external action", name)
		}
	}
}

// A removal checks the type, the cluster and the use before it removes; a rename checks the cluster and the name first.
func TestRemoveAndRenameCheckFirst(t *testing.T) {
	rm := script(t, "switch_remove")
	rmBody := rm[strings.LastIndex(rm, "try {"):]
	last := strings.Index(rmBody, "Hyper-V\\Remove-VMSwitch")
	for _, want := range []string{"'external_switch'", "'clustered_host'", "'switch_in_use'", "'switch_renamed'"} {
		if i := strings.Index(rmBody, want); i < 0 || i > last {
			t.Errorf("switch_remove: %s is not checked before the removal", want)
		}
	}
	set := script(t, "switch_set")
	setBody := set[strings.LastIndex(set, "try {"):]
	rename := strings.Index(setBody, "Hyper-V\\Rename-VMSwitch")
	for _, want := range []string{"'clustered_host'", "'exists'", "'external_type_change'"} {
		if i := strings.Index(setBody, want); i < 0 || i > rename {
			t.Errorf("switch_set: %s is not checked before the rename", want)
		}
	}
	// The refusal names the tool that can make the change: Failover Cluster Manager does not manage virtual switches.
	for name, body := range map[string]string{"switch_remove": rm, "switch_set": set, "switch_external_set": script(t, "switch_external_set")} {
		if !strings.Contains(body, "Change it with Hyper-V Manager on each node.") {
			t.Errorf("%s: the cluster refusal does not name Hyper-V Manager", name)
		}
	}
	// A cluster node only warns on a create: the same name must be made on every node.
	cr := script(t, "switch_create")
	if !strings.Contains(cr, "clusterNode = (Test-ClusterNode)") || strings.Contains(cr[strings.LastIndex(cr, "try {"):], "'clustered_host'") {
		t.Error("switch_create must warn on a cluster node, not refuse")
	}
}

// Every adapter change finds its VM and adapter by ID, refuses a clustered or shielded VM, and checks the generation or the state first.
func TestAdapterScriptsAreGuarded(t *testing.T) {
	for _, name := range []string{"vm_nic_add", "vm_nic_remove", "vm_nic_set"} {
		s := script(t, name)
		for _, want := range []string{"Assert-VmChangeable $vm", "Assert-VmNotBusy $vm", "Get-TargetVm (Get-Text $p 'vmId')", "    Import-HyperV\n"} {
			if !strings.Contains(s, want) {
				t.Errorf("%s lacks %s", name, want)
			}
		}
	}
	for _, name := range []string{"vm_nic_add", "vm_nic_remove"} {
		if !strings.Contains(script(t, name), "Assert-NicAddRemove $vm") {
			t.Errorf("%s does not check the generation", name)
		}
	}
	lib := script(t, "vm_nic_add")
	fn := lib[strings.Index(lib, "function Assert-NicAddRemove"):]
	fn = fn[:strings.Index(fn, "\n}\n")]
	if !strings.Contains(fn, "Assert-VmOff $fn_Vm") || !strings.Contains(fn, "'off', 'running'") {
		t.Error("a Gen 1 VM must be off, and a Gen 2 VM off or running, to add or remove an adapter")
	}
	// A static address is refused while the VM runs, and every request is checked before its first change.
	set := script(t, "vm_nic_set")
	body := set[strings.LastIndex(set, "\ntry {\n"):]
	off, first := strings.Index(body, "Assert-VmOff $vm"), strings.Index(body, "Hyper-V\\Disconnect-VMNetworkAdapter")
	if off < 0 || first < 0 || off > first {
		t.Errorf("the VM-off check (%d) must come before the first change (%d)", off, first)
	}
	if !strings.Contains(set, "'switch_missing'") && !strings.Contains(script(t, "vm_nic_add"), "'switch_missing'") {
		t.Error("a missing switch is not its own refusal")
	}
	// A clustered machine's switch is one the server checked on every node, and the cluster's copy is refreshed after it.
	for _, want := range []string{"'cluster_switch_unchecked'", "Get-Text $p '_clusterSwitch'", "Update-ClusterVirtualMachineConfiguration -VMId $vm.Id", "'cluster_refresh_failed'"} {
		if !strings.Contains(body, want) {
			t.Errorf("vm_nic_set lacks %s", want)
		}
	}
	// A connection that Hyper-V refuses takes the adapter just added away again.
	add := script(t, "vm_nic_add")
	if !strings.Contains(add, "Hyper-V\\Remove-VMNetworkAdapter -VMNetworkAdapter $added") {
		t.Error("a refused connection leaves the new adapter behind")
	}
}
