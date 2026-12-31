package replica

import (
	"encoding/json"
	"os"
	"regexp"
	"sort"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
)

const (
	vmID   = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	peerID = "b1ff204a-031a-4097-8b66-7d5b4533771d"
	opID   = "0a5c28d8-9d52-4a3e-9d9a-6f6c59d75a14"
)

// The drops name the foundation's reads and this package's own read: the catalog needs them.
func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(core.Actions(), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// FOUNDATION section 4: tier, permission, operation kind, wait and confirmation subject of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm          rbac.Permission
		subject, kind string
		tier3         bool
		ends          bool
		timeout       int
	}
	want := map[string]row{
		"replica_configure_host":   {rbac.PermHyperVManage, "device", KindConfigure, true, false, 120},
		"replica_unconfigure_host": {rbac.PermHyperVManage, "device", KindUnconfigure, true, false, 120},
		"replica_enable":           {rbac.PermHyperVManage, "vmName", KindEnable, true, false, 120},
		"replica_status":           {rbac.PermHyperVView, "", "", false, false, 120},
		"replica_failover_test":    {rbac.PermHyperVManage, "vmName", "", true, false, 300},
		"replica_failover_planned": {rbac.PermHyperVDestroy, "vmName", KindPlanned, true, true, 120},
		"replica_reverse":          {rbac.PermHyperVDestroy, "vmName", KindReverse, true, true, 120},
		"replica_remove":           {rbac.PermHyperVDestroy, "vmName", "", true, false, 120},
		// The unplanned failover (ADR-0115 section 6.2): it may end the VM's run on the primary if the primary is in fact alive, but the
		// operation itself never turns a VM off, so EndsVM stays with the roll back.
		"replica_failover_unplanned": {rbac.PermHyperVDestroy, "vmName", KindUnplanned, true, false, 120},
		"replica_failover_complete":  {rbac.PermHyperVDestroy, "vmName", "", true, false, 120},
		"replica_failover_rollback":  {rbac.PermHyperVDestroy, "vmName", "", true, true, 120},
	}
	// The wave-3 actions are not tier 3, so they have a table of their own below.
	rest := map[string]struct {
		perm                      rbac.Permission
		confirm, changes, destroy bool
		timeout                   int
	}{
		"replica_suspend":         {rbac.PermHyperVManage, true, true, false, 120},
		"replica_resume":          {rbac.PermHyperVManage, false, true, false, 120},
		"replica_resync":          {rbac.PermHyperVManage, true, true, false, 300},
		"replica_recovery_points": {rbac.PermHyperVView, false, false, false, 120},
	}
	if len(Actions()) != len(want)+len(rest) {
		t.Fatalf("%d actions, want %d", len(Actions()), len(want)+len(rest))
	}
	c := catalog(t)
	for name, w := range rest {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() || a.Destructive != w.destroy || a.Changes != w.changes || a.Timeout != w.timeout || a.Operation != "" {
			t.Errorf("%s: permission %s confirm %v step-up %v changes %v timeout %d operation %q", name, a.Permission, a.NeedsConfirm(), a.NeedsStepUp(), a.Changes, a.Timeout, a.Operation)
		}
		// A change is refused while a failover of the VM is in flight, and on a clustered VM; a read is neither.
		if (a.Gated && a.Guard != nil) != w.changes {
			t.Errorf("%s: gated %v guard %v", name, a.Gated, a.Guard != nil)
		}
	}
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Subject != w.subject || a.Operation != w.kind || a.EndsVM != w.ends || a.Timeout != w.timeout {
			t.Errorf("%s: permission %s subject %q operation %q ends %v timeout %d", name, a.Permission, a.Subject, a.Operation, a.EndsVM, a.Timeout)
		}
		// A tier 3 action asks for the typed confirmation and a step-up; the read asks for neither.
		if a.NeedsConfirm() != w.tier3 || a.NeedsStepUp() != w.tier3 || a.Destructive != w.tier3 {
			t.Errorf("%s: confirm %v step-up %v destructive %v, want tier 3 = %v", name, a.NeedsConfirm(), a.NeedsStepUp(), a.Destructive, w.tier3)
		}
		if w.tier3 && (a.Wait != 2*time.Minute || !a.Changes || a.Keep != 7*24*time.Hour) {
			t.Errorf("%s: wait %v changes %v keep %v", name, a.Wait, a.Changes, a.Keep)
		}
		if a.NoHold || a.Registered || a.Control != "" || a.Reserve != nil || a.IsNative() {
			t.Errorf("%s: noHold %v registered %v control %q", name, a.NoHold, a.Registered, a.Control)
		}
	}
	if a, _ := c.Lookup("hyperv.replica_status"); a.Changes || a.Keep != time.Hour || a.Confirm {
		t.Error("replica_status is not a plain read")
	}
}

// Only these five start an operation, and the peer is a parameter of exactly the four that name another host.
func TestOperationsAndPeers(t *testing.T) {
	ops := map[string]string{"hyperv.replica_configure_host": KindConfigure, "hyperv.replica_unconfigure_host": KindUnconfigure, "hyperv.replica_enable": KindEnable, "hyperv.replica_failover_planned": KindPlanned, "hyperv.replica_reverse": KindReverse,
		"hyperv.replica_failover_unplanned": KindUnplanned}
	peers := map[string]bool{"hyperv.replica_enable": true, "hyperv.replica_failover_planned": true, "hyperv.replica_reverse": true, "hyperv.replica_failover_unplanned": true}
	kind := regexp.MustCompile(`^[a-z][a-z_]{0,29}$`)
	for _, a := range Actions() {
		if got := ops[a.Name]; got != a.Operation {
			t.Errorf("%s: operation %q, want %q", a.Name, a.Operation, got)
		}
		if a.Operation != "" && !kind.MatchString(a.Operation) {
			t.Errorf("%s: the kind %q does not match the record's constraint", a.Name, a.Operation)
		}
		has := false
		for _, p := range a.Params {
			has = has || (p.Name == "peerDeviceId" && p.Type == winmod.GUID && p.Required)
		}
		if has != peers[a.Name] {
			t.Errorf("%s: peerDeviceId = %v, want %v", a.Name, has, peers[a.Name])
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
		for _, bad := range []string{"$env:", "-ComputerName", "-CimSession", "-AsJob", "Start-Job"} {
			if strings.Contains(a.Script, bad) {
				t.Errorf("%s contains %s", a.Name, bad)
			}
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

func TestParameters(t *testing.T) {
	vm := `"vmId":"` + vmID + `","vmName":"a","opId":"` + opID + `"`
	peer := `"peerDeviceId":"` + peerID + `"`
	good := map[string]string{
		"replica_configure_host":      `{"device":"HV2","primaryServer":"hv1.corp.example","storagePath":"D:\\Replicas","opId":"` + opID + `"}`,
		"replica_unconfigure_host":    `{"device":"HV2","opId":"` + opID + `"}`,
		"replica_unconfigure_host_vm": `{"device":"HV2","notOurs":true,"opId":"` + opID + `"}`,
		"replica_enable":              `{` + vm + `,` + peer + `,"replicaServer":"hv2.corp.example","frequencySeconds":"300","recoveryPoints":4,"compression":true}`,
		"replica_status":              `{}`,
		"replica_status_vm":           `{"vmId":"` + vmID + `"}`,
		"replica_failover_test":       `{"vmId":"` + vmID + `","vmName":"a","mode":"start"}`,
		"replica_failover_planned":    `{` + vm + `,` + peer + `,"mode":"prepare"}`,
		"replica_reverse":             `{` + vm + `,` + peer + `,"switchOver":true,"startVm":true}`,
		"replica_remove":              `{"vmId":"` + vmID + `","vmName":"a"}`,
	}
	for name, p := range good {
		n := strings.TrimSuffix(name, "_vm")
		if err := validate(t, n, p); err != nil {
			t.Errorf("%s: %v", name, err)
		}
	}
	bad := map[string]string{
		"unconfigure without an opId":     `{"device":"HV2"}`,
		"configure without a server":      `{"device":"HV2","storagePath":"D:\\R","opId":"` + opID + `"}`,
		"configure with a bad folder":     `{"device":"HV2","primaryServer":"hv1","storagePath":"..\\x","opId":"` + opID + `"}`,
		"enable without a peer":           `{` + vm + `,"replicaServer":"hv2"}`,
		"enable with a path as a server":  `{` + vm + `,` + peer + `,"replicaServer":"hv2;calc"}`,
		"enable at 10 seconds":            `{` + vm + `,` + peer + `,"replicaServer":"hv2","frequencySeconds":"10"}`,
		"enable with 25 points":           `{` + vm + `,` + peer + `,"replicaServer":"hv2","recoveryPoints":25}`,
		"enable without an opId":          `{"vmId":"` + vmID + `","vmName":"a",` + peer + `,"replicaServer":"hv2"}`,
		"test without a mode":             `{"vmId":"` + vmID + `","vmName":"a"}`,
		"test with another mode":          `{"vmId":"` + vmID + `","vmName":"a","mode":"remove"}`,
		"planned with another mode":       `{` + vm + `,` + peer + `,"mode":"resume"}`,
		"planned prepare with startAfter": `{` + vm + `,` + peer + `,"mode":"prepare","startAfter":true}`,
		"reverse without switchOver":      `{` + vm + `,` + peer + `}`,
		"remove without a VM name":        `{"vmId":"` + vmID + `"}`,
		"a sent server-only parameter":    `{"vmId":"` + vmID + `","vmName":"a","_hold":{}}`,
	}
	for name, p := range bad {
		n := "replica_remove"
		switch {
		case strings.HasPrefix(name, "unconfigure"):
			n = "replica_unconfigure_host"
		case strings.HasPrefix(name, "configure"):
			n = "replica_configure_host"
		case strings.HasPrefix(name, "enable"):
			n = "replica_enable"
		case strings.HasPrefix(name, "test"):
			n = "replica_failover_test"
		case strings.HasPrefix(name, "planned"):
			n = "replica_failover_planned"
		case strings.HasPrefix(name, "reverse"):
			n = "replica_reverse"
		}
		if err := validate(t, n, p); err == nil {
			t.Errorf("%s: accepted", name)
		}
	}
}

func TestConfirmationText(t *testing.T) {
	c := catalog(t)
	for name, subject := range map[string]string{"replica_remove": "a", "replica_enable": "a", "replica_failover_planned": "a", "replica_reverse": "a", "replica_failover_test": "a", "replica_configure_host": "HV2", "replica_unconfigure_host": "HV2"} {
		a, _ := c.Lookup("hyperv." + name)
		if got := a.ConfirmText(subject); got != "hyperv."+name+":"+subject {
			t.Errorf("%s: %q", name, got)
		}
	}
}

func TestResultsAreStrict(t *testing.T) {
	c := catalog(t)
	started := `{"opId":"` + opID + `","jobId":null,"state":"running","revision":3,"epoch":1,"alreadyStarted":false}`
	done := `{"done":true,"old":"{}","new":"{}","state":"disabled","mode":"none","health":"not_applicable","protection":{"protected":true,"reasons":["registered"]}}`
	vm := `{"scope":"vm","host":null,"vm":{"vmId":"` + vmID + `","name":"a","state":"replicating","mode":"primary","health":"normal","relationship":"simple","primaryServer":"hv1","replicaServer":"hv2","replicaPort":80,` +
		`"authentication":"kerberos","frequencySeconds":300,"compression":true,"lastReplication":"2026-12-17T10:00:00Z","pendingBytes":0,"missedCycles":0,"allowed":["failover_prepare","remove"],` +
		`"protection":{"protected":true,"reasons":["registered","vtpm"]},"unencrypted":true}}`
	host := `{"scope":"host","host":{"enabled":true,"authentication":"kerberos","kerberosPort":80,"allowAnyServer":false,"firewall":{"present":true,"enabled":true},` +
		`"authorizations":[{"primary":"hv1","storage":"D:\\R","trustGroup":"EasyRMM"}],"vms":[{"id":"` + vmID + `","name":"a","state":"replicating","mode":"replica","health":"normal"}],"truncated":false},"vm":null}`
	ok := map[string][]string{
		"replica_configure_host": {started}, "replica_unconfigure_host": {started}, "replica_enable": {started}, "replica_failover_planned": {started}, "replica_reverse": {started},
		"replica_failover_test": {done}, "replica_remove": {done}, "replica_status": {vm, host},
	}
	for name, datas := range ok {
		a, _ := c.Lookup("hyperv." + name)
		for _, data := range datas {
			res, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + data + `,"error":null}`)
			if err != nil || !res.OK {
				t.Errorf("%s: %v", name, err)
			}
			extra := strings.Replace(data, `{`, `{"extra":1,`, 1)
			if _, err := a.ParseResult(winmod.ResultPrefix + `{"ok":true,"version":1,"data":` + extra + `,"error":null}`); err == nil {
				t.Errorf("%s took a field it does not declare", name)
			}
		}
	}
}

// code is a script without its comments.
func code(s string) string {
	var out []string
	for _, line := range strings.Split(s, "\n") {
		c, _, _ := strings.Cut(line, " #")
		if !strings.HasPrefix(strings.TrimSpace(c), "#") {
			out = append(out, c)
		}
	}
	return strings.Join(out, "\n")
}

func readFile(t *testing.T, name string) string {
	t.Helper()
	b, err := os.ReadFile(name)
	if err != nil {
		t.Fatal(err)
	}
	return string(b)
}

const (
	sharedFrom = "# ==== replica rules (WP-R)"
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

// The steps file cannot see the scripts' library, and the scripts cannot see the steps file: the table and the state read are in both.
func TestSharedBlockIsIdentical(t *testing.T) {
	lib, steps := readFile(t, "src/lib.txt"), readFile(t, "src/steps.psm1")
	if sharedBlock(t, lib) != sharedBlock(t, steps) {
		t.Fatal("the shared block of src/lib.txt and src/steps.psm1 differ")
	}
	if b := sharedBlock(t, steps); strings.Contains(b, "$p.") || strings.Contains(b, "Test-Param") {
		t.Error("the shared block reads a request parameter, which the runner has none of")
	}
}

var tableRow = regexp.MustCompile(`(?m)^\s*'([a-z_]+)\|([a-z_]+)\|([a-z_]+)'`)

// The (state, action) table of the host's library is the table of table.go, row for row.
func TestTableIsTheHostsTable(t *testing.T) {
	var host []string
	for _, m := range tableRow.FindAllStringSubmatch(sharedBlock(t, readFile(t, "src/lib.txt")), -1) {
		host = append(host, m[1]+"|"+m[2]+"|"+m[3])
	}
	var server []string
	for _, r := range Rules {
		server = append(server, r.Action+"|"+r.Mode+"|"+r.State)
	}
	sort.Strings(host)
	sort.Strings(server)
	if strings.Join(host, ",") != strings.Join(server, ",") {
		t.Errorf("the library's table and table.go differ:\nlibrary %v\nserver  %v", host, server)
	}
}

// The transitions the table allows and the ones it refuses: each action starts in one place only, and every state it does not name refuses it.
func TestAllowedAndDeniedTransitions(t *testing.T) {
	type c struct {
		action, mode, state string
		ok                  bool
	}
	cases := []c{
		{TEnable, "none", "disabled", true},
		{TEnable, "primary", "replicating", false},
		{TEnable, "replica", "replicating", false},
		{TEnable, "none", "", false},
		{TFailoverTestStart, "replica", "replicating", true},
		{TFailoverTestStart, "primary", "replicating", false},
		{TFailoverTestStart, "replica", "error", false},
		{TFailoverTestStart, "test_replica", "replicating", false},
		{TFailoverTestStop, "replica", "replicating", true},
		{TFailoverTestStop, "test_replica", "replicating", false},
		{TFailoverPrepare, "primary", "replicating", true},
		{TFailoverPrepare, "primary", "prepared_for_failover", false},
		{TFailoverPrepare, "primary", "initial_replication_in_progress", false},
		{TFailoverPrepare, "primary", "suspended", false},
		{TFailoverPrepare, "replica", "replicating", false},
		{TFailoverCancel, "primary", "prepared_for_failover", true},
		{TFailoverCancel, "primary", "replicating", false},
		{TFailoverCancel, "replica", "prepared_for_failover", false},
		{TFailoverSwitch, "replica", "replicating", true},
		{TFailoverSwitch, "primary", "prepared_for_failover", false},
		{TFailoverSwitch, "replica", "failed_over", false},
		{TFailoverSwitch, "replica", "error", false},
		{TReverse, "replica", "failed_over_waiting_completion", true},
		{TReverse, "replica", "failed_over", true},
		{TReverse, "replica", "replicating", false},
		{TReverse, "primary", "failed_over", false},
		{TRemove, "primary", "replicating", true},
		{TRemove, "primary", "ready_for_initial_replication", true},
		{TRemove, "replica", "failed_over", true},
		// The placeholder of a rolled-back replica_enable; no other direction or state gains it.
		{TRemove, "replica", "waiting_for_initial_replication", true},
		{TRemove, "replica", "ready_for_initial_replication", false},
		{TRemove, "replica", "initial_replication_in_progress", false},
		{TSuspend, "primary", "replicating", true},
		{TSuspend, "primary", "suspended", false},
		{TSuspend, "primary", "prepared_for_failover", false},
		{TSuspend, "replica", "replicating", false},
		{TResume, "primary", "suspended", true},
		{TResume, "primary", "error", true},
		{TResume, "primary", "replicating", false},
		{TResume, "primary", "resynchronize_suspended", false},
		{TResume, "replica", "suspended", false},
		{TResync, "primary", "resynchronize_suspended", true},
		{TResync, "primary", "error", false},
		{TResync, "primary", "suspended", false},
		{TResync, "replica", "resynchronize_suspended", false},
		{TRemove, "primary", "disabled", false},
		{TRemove, "none", "disabled", false},
		{TRemove, "primary", "prepared_for_failover", false},
		{TRemove, "replica", "failed_over_waiting_completion", false},
		{TRemove, "primary", "resynchronizing", false},
		{TRemove, "primary", "recovery_in_progress", false},
		{TRemove, "primary", "failback_in_progress", false},
		{TRemove, "test_replica", "replicating", false},
		{TRemove, "extended_replica", "replicating", false},
		{"nothing", "primary", "replicating", false},
	}
	for _, x := range cases {
		if got := Allowed(x.action, x.mode, x.state); got != x.ok {
			t.Errorf("%s in %s/%s: allowed %v, want %v", x.action, x.mode, x.state, got, x.ok)
		}
	}
	// A test replica and an extended replica are never acted on.
	for _, r := range Rules {
		if r.Mode == "test_replica" || r.Mode == "extended_replica" {
			t.Errorf("the table acts on a %s: %v", r.Mode, r)
		}
	}
	if got := strings.Join(AllowedFor("primary", "replicating"), ","); got != "failover_prepare,remove,suspend" {
		t.Errorf("a replicating primary may: %s", got)
	}
	if got := AllowedFor("none", "disabled"); len(got) != 1 || got[0] != TEnable {
		t.Errorf("a VM without replication may: %v", got)
	}
	if got := strings.Join(AllowedFor("primary", "error"), ","); got != "remove,resume" {
		t.Errorf("a primary in error may: %s", got)
	}
	if got := strings.Join(AllowedFor("primary", "resynchronize_suspended"), ","); got != "remove,resync" {
		t.Errorf("a primary waiting for a resynchronization may: %s", got)
	}
}

func TestTableAction(t *testing.T) {
	for _, x := range []struct {
		name   string
		params map[string]any
		want   string
	}{
		{"hyperv.replica_enable", nil, TEnable},
		{"replica_failover_test", map[string]any{"mode": "start"}, TFailoverTestStart},
		{"replica_failover_test", map[string]any{"mode": "stop"}, TFailoverTestStop},
		{"replica_failover_planned", map[string]any{"mode": "prepare"}, TFailoverPrepare},
		{"replica_failover_planned", map[string]any{}, TFailoverPrepare},
		{"replica_failover_planned", map[string]any{"mode": "cancel"}, TFailoverCancel},
		{"replica_reverse", map[string]any{"switchOver": true}, TFailoverSwitch},
		{"replica_reverse", map[string]any{"switchOver": false}, TReverse},
		{"replica_remove", nil, TRemove},
		{"replica_status", nil, ""},
		{"replica_configure_host", nil, ""},
	} {
		if got := TableAction(x.name, x.params); got != x.want {
			t.Errorf("%s %v: %q, want %q", x.name, x.params, got, x.want)
		}
	}
}

// Every refusal code a script of this package prints has a sentence in the console's table (the module-wide test reads the bodies and the
// libraries; the steps file is the runner's and is read here); the one code only the steps print is shown by the journal's own message.
func TestEveryRefusalHasAText(t *testing.T) {
	table := readFile(t, "../../../../../web/src/pages/devices/modules/hyperv/replica/refusals.ts")
	all := table
	for _, area := range []string{"core", "lifecycle", "host", "hostops", "network"} {
		all += readFile(t, "../../../../../web/src/pages/devices/modules/hyperv/"+area+"/refusals.ts")
	}
	journalOnly := map[string]bool{"replica_cannot_undo": true, "replica_work_running": true, "replica_not_settled": true, "replica_primary_live": true}
	for _, m := range regexp.MustCompile(`Stop-With\s+'([a-z][a-z0-9_]*)'`).FindAllStringSubmatch(readFile(t, "src/steps.psm1"), -1) {
		if journalOnly[m[1]] {
			continue
		}
		if !regexp.MustCompile(`(?m)^\s*` + m[1] + `:\s*"`).MatchString(all) {
			t.Errorf("the refusal %q has no text in the console's tables", m[1])
		}
	}
}

// Remove-VMReplication throws a NullReference VirtualizationException on a real host when given -VM <object> or a piped VM (found on two real
// hosts), and -VMName is not allowed by the by-ID rule: both removals pipe the replication object from Get-VMReplication.
func TestRemoveVMReplicationIsPipedByObject(t *testing.T) {
	for _, f := range []string{"src/replica_remove.body", "src/steps.psm1"} {
		b := code(readFile(t, f))
		if !strings.Contains(b, `| Hyper-V\Remove-VMReplication `) || !strings.Contains(b, `Hyper-V\Get-VMReplication -VM `) {
			t.Errorf("%s does not pipe Get-VMReplication into Remove-VMReplication", f)
		}
		if regexp.MustCompile(`Remove-VMReplication\s+-(VM|VMName)\b`).MatchString(b) {
			t.Errorf("%s calls Remove-VMReplication with -VM or -VMName", f)
		}
	}
}

// replica_remove calls Remove-VMReplication and nothing else: not the leftover path, not a file, a VM, a disk or a checkpoint.
func TestRemoveCallsRemoveVMReplicationOnly(t *testing.T) {
	b := code(readFile(t, "src/replica_remove.body"))
	if n := strings.Count(b, `Hyper-V\Remove-VMReplication`); n != 1 {
		t.Errorf("replica_remove calls Remove-VMReplication %d times", n)
	}
	rest := strings.Replace(b, `Hyper-V\Remove-VMReplication`, "", 1)
	for _, bad := range []string{"Remove-", "Delete", "Remove-FileSafely", "Remove-OwnFile", "Remove-FolderIfEmpty", "leftover", "Leftover", "_registeredVmIds",
		"Stop-VM", "Start-VM", "Move-VM", "Export-VM", "Import-VM", "Stop-VMFailover", "Start-VMFailover", "Set-VMReplication"} {
		if strings.Contains(rest, bad) {
			t.Errorf("replica_remove contains %s", bad)
		}
	}
	a, _ := catalog(t).Lookup("hyperv.replica_remove")
	if a.Registered || a.Operation != "" {
		t.Error("replica_remove goes through the deleting path or an operation")
	}
	// The scripts the registered-VM list is sent to are the deleting ones; no action here asks for it.
	for _, x := range Actions() {
		if x.Registered {
			t.Errorf("%s asks for the registered-VM list, which is for deleting", x.Name)
		}
		body := readFile(t, "src/"+strings.TrimPrefix(x.Name, "hyperv.")+".body")
		if strings.Contains(body, "_registeredVmIds") {
			t.Errorf("%s reads the registered-VM list, which is for deleting", x.Name)
		}
	}
}

// Rule 7: nothing of this package deletes a file, a VM or a disk, and no output of an operation is a leftover candidate, so the leftover
// listing never offers, and the deletion never reaches, a replica VM's configuration or its virtual TPM.
func TestNothingDeletesAndNoLeftoverCandidates(t *testing.T) {
	deleting := regexp.MustCompile(`Remove-Item|\.Delete\(|\]::Delete|Remove-FileSafely|Remove-OwnFile|Remove-FolderIfEmpty|Remove-VM\b|Remove-VHD|Remove-VMSnapshot|Remove-VMCheckpoint|Hyper-V\\Remove-VM\s`)
	for _, f := range []string{"src/lib.txt", "src/steps.psm1", "src/replica_configure_host.body", "src/replica_unconfigure_host.body", "src/replica_enable.body", "src/replica_failover_planned.body",
		"src/replica_failover_test.body", "src/replica_remove.body", "src/replica_reverse.body", "src/replica_status.body",
		"src/replica_failover_unplanned.body", "src/replica_failover_complete.body", "src/replica_failover_rollback.body"} {
		s := readFile(t, f)
		for i, line := range strings.Split(s, "\n") {
			code, _, _ := strings.Cut(line, " #")
			if strings.HasPrefix(strings.TrimSpace(code), "#") {
				continue
			}
			if deleting.MatchString(code) {
				t.Errorf("%s:%d deletes: %s", f, i+1, strings.TrimSpace(line))
			}
		}
	}
	for _, f := range []string{"src/steps.psm1", "src/lib.txt"} {
		for _, m := range regexp.MustCompile(`Add-OpOutput\s+\$\w+\s+'(\w+)'\s+\S+\s+(?:\d+|\(\[int\]\$Step\.index\))\s+(\S+)`).FindAllStringSubmatch(readFile(t, f), -1) {
			if m[2] != "$false" {
				t.Errorf("%s records %s as a leftover candidate", f, m[1])
			}
			if m[1] != "vm" {
				t.Errorf("%s records an output of kind %s", f, m[1])
			}
		}
	}
	// The protection read: a registered or planned VM with the ID, and its virtual TPM.
	lib := readFile(t, "src/lib.txt")
	for _, want := range []string{"function Get-RpProtection", "'registered'", "'vtpm'", "'planned'", "Msvm_PlannedComputerSystem", "TpmEnabled"} {
		if !strings.Contains(lib, want) {
			t.Errorf("the protection read lacks %s", want)
		}
	}
	// A result always says whether the replica VM is protected.
	for _, f := range []string{"src/replica_status.body"} {
		if !strings.Contains(readFile(t, f), "Get-RpProtection") {
			t.Errorf("%s does not report the protection", f)
		}
	}
	if !strings.Contains(lib, "protection = (Get-RpProtection") {
		t.Error("a change's result does not report the protection")
	}
}

// Every Hyper-V call finds the VM by its ID and goes through the VM object, in the bodies and in the steps.
func TestFindsVMsByID(t *testing.T) {
	for _, f := range []string{"src/replica_enable.body", "src/replica_failover_planned.body", "src/replica_failover_test.body", "src/replica_remove.body", "src/replica_reverse.body"} {
		s := readFile(t, f)
		if !strings.Contains(s, "Get-TargetVm (Get-Text $p 'vmId') (Get-Text $p 'vmName')") || !strings.Contains(s, "Assert-VmChangeable $vm") || !strings.Contains(s, "Assert-VmNotBusy $vm") || !strings.Contains(s, "    Import-HyperV\n") {
			t.Errorf("%s does not find the VM by ID and refuse a clustered or shielded one", f)
		}
	}
	steps := readFile(t, "src/steps.psm1")
	for _, bad := range []string{"-VMName", "-Name $"} {
		if strings.Contains(steps, bad) {
			t.Errorf("the steps file finds something by name: %s", bad)
		}
	}
	// A change reads the real state under the host lock and goes through the table.
	for _, f := range []string{"src/replica_failover_test.body", "src/replica_remove.body"} {
		s := readFile(t, f)
		i := strings.Index(s, "Lock-OpJournal")
		j := strings.Index(s, "Assert-RpAllowed")
		k := strings.Index(s, "Unlock-OpJournal")
		l := strings.Index(s, "Hyper-V\\")
		if i < 0 || j < i || k < j || l < j || l > k {
			t.Errorf("%s does not read the state, check the table and change under the host lock", f)
		}
	}
	for _, f := range []string{"src/replica_enable.body", "src/replica_failover_planned.body", "src/replica_reverse.body"} {
		s := readFile(t, f)
		if i, j, k := strings.Index(s, "Lock-OpJournal"), strings.Index(s, "Assert-RpAllowed"), strings.Index(s, "Start-HvOperation"); i < 0 || j < i || k < j {
			t.Errorf("%s does not check the table under the host lock before it starts the operation", f)
		}
	}
}

var stepFn = regexp.MustCompile(`(?m)^function (Invoke-Step|Test-Step|Work|Undo|Get-Safe)-([A-Za-z_]+)`)

// fnBody is the text of a function of the steps file.
func fnBody(t *testing.T, steps, name string) string {
	t.Helper()
	i := strings.Index(steps, "function "+name+"(")
	if i < 0 {
		return ""
	}
	rest := steps[i+1:]
	if j := strings.Index(rest, "\nfunction "); j >= 0 {
		rest = rest[:j]
	}
	return rest
}

// The journal of each operation: the steps, their safe states and what a rollback does. Planned failover is two operations (the runner is one
// computer's), each with safe states, every step that changes something re-reads the real state first, and nothing is started after a restart
// (the runner starts nothing after one; Resume asks each step's Test-Step before it does anything again).
func TestJournalSequencesSafeStatesAndRollbacks(t *testing.T) {
	steps := readFile(t, "src/steps.psm1")
	kinds := map[string][]string{
		"replica_configure":          {"configure"},
		"replica_enable":             {"enable", "start_initial"},
		"replica_failover_planned":   {"quiesce", "send_delta", "authorize_reverse", "cancel", "start"},
		"replica_reverse":            {"fail_over", "reverse", "start_initial", "start"},
		"replica_failover_unplanned": {"fail_over", "start"},
	}
	for kind, names := range kinds {
		if !strings.Contains(steps, "function Get-Safe-"+kind+"(") {
			t.Errorf("%s has no safe state", kind)
		}
		for _, n := range names {
			for _, fn := range []string{"Invoke-Step-" + kind + "-" + n, "Test-Step-" + kind + "-" + n} {
				if fnBody(t, steps, fn) == "" {
					t.Errorf("no %s", fn)
				}
			}
		}
	}
	// The long calls run in a work task of the runner, not in its loop.
	for _, w := range []string{"replica_failover_planned-send_delta", "replica_reverse-fail_over", "replica_failover_unplanned-fail_over"} {
		if !strings.Contains(fnBody(t, steps, "Invoke-Step-"+w), "work = $true") || fnBody(t, steps, "Work-"+w) == "" {
			t.Errorf("%s is not a work step", w)
		}
	}
	// A step that changes something reads the real state again, and asks the table, before it does.
	changing := map[string]string{
		"Invoke-Step-replica_enable-enable": "Hyper-V\\Enable-VMReplication", "Invoke-Step-replica_enable-start_initial": "Hyper-V\\Start-VMInitialReplication",
		"Invoke-Step-replica_failover_planned-cancel": "Hyper-V\\Stop-VMFailover", "Work-replica_failover_planned-send_delta": "Hyper-V\\Start-VMFailover",
		"Invoke-Step-replica_reverse-start_initial": "Hyper-V\\Start-VMInitialReplication",
		"Work-replica_reverse-fail_over":            "Hyper-V\\Start-VMFailover", "Invoke-Step-replica_reverse-reverse": "Hyper-V\\Set-VMReplication",
		"Invoke-Step-replica_failover_planned-quiesce": "Start-RpGuestShutdown",
		// The unplanned failover reads the state, asks the table and checks that this replica's primary is the host found down, then fails over.
		"Work-replica_failover_unplanned-fail_over": "Assert-RpPrimaryIs",
	}
	for fn, call := range changing {
		b := fnBody(t, steps, fn)
		i, j, k := strings.Index(b, "Get-RpSnapshot"), strings.Index(b, "Assert-RpAllowed"), strings.Index(b, call)
		if fn == "Invoke-Step-replica_enable-start_initial" || fn == "Invoke-Step-replica_reverse-start_initial" {
			// the state is compared by name here: the first copy may start from one state only
			j = strings.Index(b, "ready_for_initial_replication")
		}
		if i < 0 || j < i || k < j {
			t.Errorf("%s does not read the real state and check the table before %s", fn, call)
		}
	}
	// The authorization of the reversed replication is made only on a prepared primary, after this host was judged able to receive it (the planned
	// failover's first part still has this host's virtual machine, so a failure leaves it the primary).
	if b := fnBody(t, steps, "Invoke-Step-replica_failover_planned-authorize_reverse"); !strings.Contains(b, "prepared_for_failover") || !strings.Contains(b, "-AllowedPrimaryServer") ||
		strings.Index(b, "Assert-RpReverseReady") > strings.Index(b, "Hyper-V\\Set-VMReplication") || strings.Index(b, "prepared_for_failover") > strings.Index(b, "Hyper-V\\Set-VMReplication") {
		t.Error("the reverse authorization is not made only on a prepared primary, after the readiness check")
	}
	// The first part of a planned failover is canceled before the switch-over only: its rollbacks cancel the preparation, none of its steps
	// can switch anything over, and the second part's failover is undone only while it is not yet committed.
	if b := fnBody(t, steps, "Undo-replica_undo_prepare"); !strings.Contains(b, "prepared_for_failover") || !strings.Contains(b, "Stop-VMFailover") {
		t.Error("the preparation's rollback does not cancel only a prepared failover")
	}
	if b := fnBody(t, steps, "Undo-replica_undo_failover"); !strings.Contains(b, "failed_over_waiting_completion") {
		t.Error("the failover's rollback does not stop at a committed failover")
	}
	if b := fnBody(t, steps, "Undo-replica_undo_reverse"); !strings.Contains(b, "Stop-With 'replica_cannot_undo'") {
		t.Error("a reversal can be rolled back")
	}
	planned := readFile(t, "src/replica_failover_planned.body")
	for _, want := range []string{"name = 'quiesce'", "rollback = 'replica_undo_quiesce'", "name = 'send_delta'", "rollback = 'replica_undo_prepare'", "name = 'authorize_reverse'", "Assert-RpReverseReady", "name = 'cancel'", "name = 'start'",
		"Start-HvOperation 'replica_failover_planned' 'replica_failover_planned'", "Assert-RpAllowed 'failover_prepare'", "Assert-RpAllowed 'failover_cancel'"} {
		if !strings.Contains(planned, want) {
			t.Errorf("replica_failover_planned lacks %s", want)
		}
	}
	// The canceling steps have no rollback: canceling is the way out, it is not undone.
	if i := strings.Index(planned, "name = 'cancel'"); i < 0 || strings.Contains(planned[i:i+300], "rollback") {
		t.Error("the cancel step has a rollback")
	}
	rev := readFile(t, "src/replica_reverse.body")
	for _, want := range []string{"name = 'fail_over'", "rollback = 'replica_undo_failover'", "name = 'reverse'", "rollback = 'replica_undo_reverse'", "name = 'start'",
		"Start-HvOperation 'replica_reverse' 'replica_reverse'", "Assert-RpAllowed 'failover_switch'", "Assert-RpAllowed 'reverse'"} {
		if !strings.Contains(rev, want) {
			t.Errorf("replica_reverse lacks %s", want)
		}
	}
	// Every rollback name a body gives has an Undo function, and the other way round.
	var named, defined []string
	for _, f := range []string{"configure_host", "unconfigure_host", "enable", "failover_planned", "reverse"} {
		for _, m := range regexp.MustCompile(`rollback = '([a-z_]+)'`).FindAllStringSubmatch(readFile(t, "src/replica_"+f+".body"), -1) {
			named = append(named, m[1])
		}
	}
	for _, m := range stepFn.FindAllStringSubmatch(steps, -1) {
		if m[1] == "Undo" {
			defined = append(defined, m[2])
		}
	}
	sort.Strings(named)
	sort.Strings(defined)
	if strings.Join(named, ",") != strings.Join(defined, ",") {
		t.Errorf("rollbacks named %v, defined %v", named, defined)
	}
}

// The steps keep the failure-safety rules: nothing is canceled, killed or started in the background, nothing is turned off, and the runner's
// own loop never waits for long.
func TestStepsKeepTheRules(t *testing.T) {
	s := readFile(t, "src/steps.psm1")
	for _, bad := range []string{"Remove-Item", ".Delete(", "Start-Job", "Start-ThreadJob", "-AsJob", "[powershell]::Create", "Start-Process", "TerminateJob", "Stop-Job",
		"KillJob", "Invoke-Expression", "$env:", "-ComputerName", "-CimSession", "Stop-VM ", "Stop-Computer", "Restart-Computer", "Restart-Service", "Start-Sleep", "-Force"} {
		if strings.Contains(s, bad) {
			t.Errorf("the steps file contains %s", bad)
		}
	}
	// Every Hyper-V cmdlet is module-qualified.
	for i, line := range strings.Split(s, "\n") {
		code, _, _ := strings.Cut(line, " #")
		if strings.HasPrefix(strings.TrimSpace(code), "#") {
			continue
		}
		for _, m := range regexp.MustCompile(`\b(Get|New|Set|Remove|Start|Stop|Enable|Measure|Test)-VM[A-Za-z]*`).FindAllStringIndex(code, -1) {
			if m[0] < len(`Hyper-V\`) || code[m[0]-len(`Hyper-V\`):m[0]] != `Hyper-V\` {
				if !strings.Contains(code[m[0]:m[1]], "-VM") || strings.HasPrefix(code[m[0]:m[1]], "Start-RpVm") {
					continue
				}
				t.Errorf("steps.psm1:%d: %q is not module-qualified", i+1, code[m[0]:m[1]])
			}
		}
	}
	// The guest is asked to shut down, never turned off, and the VM is started through the state change of the VM's own system.
	if !strings.Contains(s, "InitiateShutdown") || strings.Contains(s, "RequestedState = [uint16]3") {
		t.Error("the quiesce step does not only ask the guest to shut down")
	}
}

// The scripts take no more of the host than they must: configure_host touches the replication server, the authorization entry and the one
// firewall rule; the rule is found by its internal name, never by its display name.
func TestConfigureHostTouchesOnlyReplication(t *testing.T) {
	s := readFile(t, "src/steps.psm1")
	if !strings.Contains(s, "VIRT-HVRHTTPL-In-TCP-NoScope") || strings.Contains(s, "-DisplayName") || strings.Contains(s, "Set-NetFirewallProfile") || strings.Contains(s, "New-NetFirewallRule") {
		t.Error("the firewall is not only the one built-in rule, by its name")
	}
	for _, want := range []string{"-KerberosAuthenticationPort 80", "-AllowedAuthenticationType $auth", "-ReplicationEnabled $true", "CertificateAndKerberos"} {
		if !strings.Contains(s, want) {
			t.Errorf("configure lacks %s", want)
		}
	}
	// It leaves "allow from any server" and the default storage alone, and never turns on certificate replication.
	for _, bad := range []string{"-ReplicationAllowedFromAnyServer", "-DefaultStorageLocation", "-CertificateAuthenticationPort", "-AllowedAuthenticationType Certificate "} {
		if strings.Contains(s[:strings.Index(s, "function Undo-replica_undo_configure")], bad) {
			t.Errorf("configure sets %s", bad)
		}
	}
	body := readFile(t, "src/replica_configure_host.body")
	for _, want := range []string{"Test-RpClusterNode", "Get-RpFirewallRule", "replica_firewall_missing", "replica_port_differs", "Start-HvOperation 'replica_configure' 'replica_configure_host'"} {
		if !strings.Contains(body, want) {
			t.Errorf("replica_configure_host lacks %s", want)
		}
	}
}

// Stopping takes away only what EasyRMM's set-up added: its own authorization entries, and the server only when nobody else's settings need it.
func TestUnconfigureHostKeepsWhatItDidNotSet(t *testing.T) {
	lib := readFile(t, "src/lib.txt")
	for _, want := range []string{"-ceq 'EasyRMM'", "if ($ours.Count -eq 0) {", "if (-not $NotOurs) { Stop-With 'replica_not_ours'", "$plan.notOurs = $true", "ReplicationAllowedFromAnyServer", "Assert-RpNothingReceives", "replica_unconfigure"} {
		if !strings.Contains(lib, want) {
			t.Errorf("the plan lacks %s", want)
		}
	}
	steps := readFile(t, "src/steps.psm1")
	i := strings.Index(steps, "function Invoke-Step-replica_unconfigure-unconfigure")
	j := strings.Index(steps, "function Undo-replica_undo_unconfigure")
	if i < 0 || j < i {
		t.Fatal("no unconfigure step")
	}
	step := steps[i:j]
	if !strings.Contains(step, "(Get-Prop $plan 'notOurs') -ne $true") {
		t.Error("somebody else's primaries stop the chosen turn-off")
	}
	// The host is checked for replicas before anything goes, and the server is turned off last.
	at := func(s string) int { return strings.Index(step, s) }
	if at("Assert-RpNothingReceives") < 0 || at("Assert-RpNothingReceives") > at("Remove-VMReplicationAuthorizationEntry") ||
		at("-ReplicationEnabled $false") < at("Disable-NetFirewallRule") {
		t.Error("the step does not check first and turn the server off last")
	}
}

// The unencrypted-replication opt-in is the server's, not the script's: nothing of the scripts reads or names the setting.
func TestScriptsDoNotReadTheSetting(t *testing.T) {
	for _, a := range Actions() {
		if s := strings.ToLower(a.Script); strings.Contains(s, "allow_unencrypted") || strings.Contains(s, "allowunencrypted") || strings.Contains(s, "organizations") {
			t.Errorf("%s names the organization's setting", a.Name)
		}
	}
}
