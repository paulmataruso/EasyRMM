package host

import (
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
)

func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(core.Actions(), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// ADR-0099 section 4: tier, permission, timeout, wait, subject, operation kind, reserve and EndsVM of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm            rbac.Permission
		timeout         int
		wait            time.Duration
		confirm, change bool
		drops           string
	}
	const m = time.Minute
	want := map[string]row{
		"host_set":        {rbac.PermHyperVManage, 120, 5 * m, true, true, "hyperv.status"},
		"service_restart": {rbac.PermHyperVManage, 120, 5 * m, true, true, ""},
		"health":          {rbac.PermHyperVView, 300, 0, false, false, ""},
	}
	c := catalog(t)
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.Wait != w.wait || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() || a.Changes != w.change {
			t.Errorf("%s: %+v", name, a)
		}
		if strings.Join(a.Invalidates, ",") != w.drops {
			t.Errorf("%s drops %v, want %q", name, a.Invalidates, w.drops)
		}
		if a.Operation != "" || a.Reserve != nil || a.EndsVM || a.Registered || a.Quick || a.IsNative() || a.NoHold {
			t.Errorf("%s is not an operation, reserves nothing and ends no VM: %+v", name, a)
		}
		if w.confirm && (a.Subject != "device" || !a.SubjectIsDeviceName) {
			t.Errorf("%s: the typed name is the computer's: subject %q", name, a.Subject)
		}
	}
	if len(Actions()) != len(want) {
		t.Errorf("%d actions, want %d", len(Actions()), len(want))
	}
	// Only health keeps state: hourly, fresh for five minutes.
	h, _ := c.Lookup("hyperv.health")
	if h.Schedule != time.Hour || h.Freshness != 5*time.Minute {
		t.Errorf("health schedule %v freshness %v", h.Schedule, h.Freshness)
	}
	for _, n := range []string{"hyperv.host_set", "hyperv.service_restart"} {
		a, _ := c.Lookup(n)
		if a.Schedule != 0 || a.Freshness != 0 {
			t.Errorf("%s keeps state", n)
		}
	}
}

// service_restart leaves Invalidates empty: the service's state changed, so every Hyper-V snapshot is dropped. host_set drops
// only the status it changes, never the inventory the cluster guard and the alerts read.
func TestDrops(t *testing.T) {
	c := catalog(t)
	set, _ := c.Lookup("hyperv.host_set")
	if len(set.Invalidates) != 1 || set.Invalidates[0] != "hyperv.status" {
		t.Errorf("host_set drops %v", set.Invalidates)
	}
	restart, _ := c.Lookup("hyperv.service_restart")
	if len(restart.Invalidates) != 0 {
		t.Errorf("service_restart names its drops %v; it drops them all", restart.Invalidates)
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

// host_set and service_restart need the computer's name typed, and the typed text is checked against the device by the server.
func TestParametersAndConfirmations(t *testing.T) {
	c := catalog(t)
	set, _ := c.Lookup("hyperv.host_set")
	for _, bad := range []string{
		`{}`,
		`{"vmPath":"D:\\VMs"}`,
		`{"device":"HV1","vmPath":"relative\\path"}`,
		`{"device":"HV1","vmPath":"D:\\a\\..\\b"}`,
		`{"device":"HV1","vhdPath":"D:\\PROGRA~1"}`,
		`{"device":"HV1","vhdPath":"D:\\a*"}`,
		`{"device":"HV1","numaSpanning":"yes"}`,
		`{"device":"HV1","enhancedSession":true}`, // its own action, hyperv.host_enhanced_session
		`{"device":"HV1","migration":true}`,
	} {
		if _, err := set.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("host_set took %s", bad)
		}
	}
	ck, err := set.Validate(json.RawMessage(`{"device":"HV1","vmPath":"D:\\VMs","vhdPath":"D:\\Disks","numaSpanning":false}`))
	if err != nil || ck.Subject != "HV1" || set.ConfirmText(ck.Subject) != "hyperv.host_set:HV1" {
		t.Errorf("host_set: %v %+v", err, ck)
	}
	if _, err := set.Validate(json.RawMessage(`{"device":"HV1","numaSpanning":true}`)); err != nil {
		t.Errorf("one setting alone: %v", err)
	}
	restart, _ := c.Lookup("hyperv.service_restart")
	for _, bad := range []string{`{}`, `{"device":"HV1","force":true}`} {
		if _, err := restart.Validate(json.RawMessage(bad)); err == nil {
			t.Errorf("service_restart took %s", bad)
		}
	}
	ck, err = restart.Validate(json.RawMessage(`{"device":"HV1"}`))
	if err != nil || restart.ConfirmText(ck.Subject) != "hyperv.service_restart:HV1" {
		t.Errorf("service_restart: %v %+v", err, ck)
	}
	health, _ := c.Lookup("hyperv.health")
	if _, err := health.Validate(json.RawMessage(`{"device":"HV1"}`)); err == nil {
		t.Error("health took a parameter it does not declare")
	}
	if _, err := health.Validate(json.RawMessage(`{}`)); err != nil {
		t.Errorf("health: %v", err)
	}
}

// What the scripts print, as the server reads it. The fixtures are written from the scripts' own code (the real outputs are the proof
// runner's, testdata/real).
func parse(t *testing.T, action, out string) *winmod.Result {
	t.Helper()
	c := catalog(t)
	a, ok := c.Lookup("hyperv." + action)
	if !ok {
		t.Fatalf("no action %s", action)
	}
	res, err := a.ParseResult(winmod.ResultPrefix + out + "\n")
	if err != nil {
		t.Fatalf("%s: %v", action, err)
	}
	return res
}

func TestResultsAreRead(t *testing.T) {
	set := parse(t, "host_set", `{"ok":true,"version":1,"data":{"done":true,"old":"{\"vmPath\":\"C:\\\\a\"}","new":"{\"vmPath\":\"D:\\\\b\"}","restartNeeded":true},"error":null}`)
	if !set.OK {
		t.Fatalf("%+v", set.Error)
	}
	var s SetResult
	if err := json.Unmarshal(set.Data, &s); err != nil || !s.Done || !s.RestartNeeded || s.Old == nil || s.New == nil {
		t.Errorf("%v %+v", err, s)
	}
	for _, code := range []string{"path_refused", "invalid_params", "clustered_host", "jobs_running", "hyperv_not_running"} {
		r := parse(t, "service_restart", `{"ok":false,"version":1,"data":null,"error":{"code":"`+code+`","message":"x"}}`)
		if r.OK || r.Error.Code != code {
			t.Errorf("%s: %+v", code, r)
		}
	}
	rs := parse(t, "service_restart", `{"ok":true,"version":1,"data":{"done":true,"old":"{\"service\":\"running\"}","new":"{\"service\":\"running\"}"},"error":null}`)
	if !rs.OK {
		t.Fatalf("%+v", rs.Error)
	}
	h := parse(t, "health", `{"ok":true,"version":1,"data":{"serviceState":"running","vmCount":3,`+
		`"critical":{"count":1,"vms":[{"id":"a","name":"web","state":"running_critical"}]},"heartbeatLost":{"count":0,"vms":[]},`+
		`"replicationApplies":false,"replicationCritical":{"count":0,"vms":[]},"autoStartOff":{"count":0,"vms":[]},`+
		`"checkpoints":{"total":1,"items":[{"vmId":"a","vmName":"web","type":"standard","created":"2026-12-01T00:00:00Z","ageSeconds":864000}]},"truncated":false},"error":null}`)
	if !h.OK {
		t.Fatalf("%+v", h.Error)
	}
	var got Health
	if err := json.Unmarshal(h.Data, &got); err != nil || got.Critical.Count != 1 || got.Checkpoints.Items[0].AgeSeconds != 864000 {
		t.Errorf("%v %+v", err, got)
	}
}

// host_set is all or nothing (ADR-0099 section 4): every precondition, NUMA's "no virtual machine runs" included, is checked before
// the first Set-VMHost, and a later failure puts the earlier changes back.
func TestHostSetChecksBeforeItChanges(t *testing.T) {
	a, ok := catalog(t).Lookup("hyperv.host_set")
	if !ok {
		t.Fatal("no host_set")
	}
	s := a.Script
	first := strings.Index(s, "Hyper-V\\Set-VMHost")
	check := strings.Index(s, "Stop-With 'vm_must_be_off'")
	if first < 0 || check < 0 || check > first {
		t.Fatal("host_set changes a setting before it has checked that no virtual machine runs")
	}
	if n := strings.Count(s, "Hyper-V\\Set-VMHost"); n != 6 {
		t.Errorf("host_set has %d Set-VMHost calls: three changes and three put-backs expected", n)
	}
	for _, want := range []string{"$applied.Add('vm')", "$applied.Add('vhd')", "$applied.Add('numa')", "$oldVmPath -ErrorAction", "$oldVhdPath -ErrorAction", "$oldNuma -ErrorAction"} {
		if !strings.Contains(s, want) {
			t.Errorf("host_set lacks %q", want)
		}
	}
}

// An entry that has ended stays in the journal for 30 days and must not block a restart of the Virtual Machine Management service:
// only a starting, running or interrupted one does, and one that cannot be read counts as open.
func TestRestartBlockerLooksAtTheEntryState(t *testing.T) {
	a, ok := catalog(t).Lookup("hyperv.service_restart")
	if !ok {
		t.Fatal("no service_restart")
	}
	if strings.Contains(a.Script, "Get-OpSubKeyNames 'Ops').Count -gt 0") {
		t.Error("service_restart is blocked by every entry in the journal, ended ones too")
	}
	if !strings.Contains(a.Script, "@('starting', 'running', 'interrupted') -contains") || !strings.Contains(a.Script, "$fn_e -eq $null") && !strings.Contains(a.Script, "$null -eq $fn_e") {
		t.Error("service_restart does not look at the entry's state")
	}
}
