package host

import (
	"errors"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/monitoring"
)

func kind(t *testing.T, name string) monitoring.ModuleKind {
	t.Helper()
	for _, k := range Alerts().Kinds {
		if k.Name == name {
			return k
		}
	}
	t.Fatalf("no kind %s", name)
	return monitoring.ModuleKind{}
}

func eval(t *testing.T, name, data string, th *int) (monitoring.Verdict, error) {
	t.Helper()
	return kind(t, name).Eval([]byte(data), th)
}

func TestKindsRegisterWithTheirDefaults(t *testing.T) {
	m := Alerts()
	if m.Module != modules.HyperV {
		t.Fatalf("module %s", m.Module)
	}
	if err := monitoring.RegisterModuleAlerts(m); err != nil {
		t.Fatal(err)
	}
	// Registering again replaces the module's kinds (the defaults are created once, by key).
	if err := monitoring.RegisterModuleAlerts(m); err != nil {
		t.Fatal(err)
	}
	if len(m.Kinds) != 6 || len(m.Defaults) != 6 || len(AlertKinds()) != 6 {
		t.Fatalf("%d kinds, %d defaults", len(m.Kinds), len(m.Defaults))
	}
	for i, n := range AlertKinds() {
		if m.Kinds[i].Name != n {
			t.Errorf("kind %d is %s, want %s", i, m.Kinds[i].Name, n)
		}
	}
	type want struct {
		key, severity string
		minutes       int
		on            bool
		threshold     int
	}
	wants := map[string]want{
		KindServiceStopped:       {"service_stopped", monitoring.SeverityCritical, 10, true, 0},
		KindVMCritical:           {"vm_critical", monitoring.SeverityCritical, 0, true, 0},
		KindHeartbeatLost:        {"heartbeat_lost", monitoring.SeverityWarning, 60, true, 0},
		KindCheckpointOld:        {"checkpoint_old", monitoring.SeverityWarning, 0, true, 7},
		KindReplicationUnhealthy: {"replication_unhealthy", monitoring.SeverityCritical, 0, true, 0},
		KindAutoStartVMOff:       {"autostart_vm_off", monitoring.SeverityWarning, 60, false, 0},
	}
	keys := map[string]bool{}
	for _, d := range m.Defaults {
		w, ok := wants[d.Kind]
		if !ok || d.Key != w.key || d.Severity != w.severity || d.Minutes != w.minutes || d.Enabled != w.on {
			t.Errorf("default %+v, want %+v", d, w)
		}
		if (d.Threshold == nil) != (w.threshold == 0) || (d.Threshold != nil && *d.Threshold != w.threshold) {
			t.Errorf("%s threshold %v", d.Kind, d.Threshold)
		}
		if keys[d.Key] {
			t.Errorf("key %s is twice", d.Key)
		}
		keys[d.Key] = true
	}
	for _, k := range m.Kinds {
		wantAction := healthAction
		if k.Name == KindServiceStopped {
			wantAction = statusAction
		}
		if k.Action != wantAction || k.Module != modules.HyperV {
			t.Errorf("%s reads %s", k.Name, k.Action)
		}
		grace := k.Name == KindServiceStopped || k.Name == KindHeartbeatLost || k.Name == KindAutoStartVMOff
		if k.Grace != grace {
			t.Errorf("%s grace = %v", k.Name, k.Grace)
		}
	}
}

func TestServiceStopped(t *testing.T) {
	v, err := eval(t, KindServiceStopped, `{"serviceState":"stopped"}`, nil)
	if err != nil || !v.Holds {
		t.Errorf("stopped: %+v %v", v, err)
	}
	v, err = eval(t, KindServiceStopped, `{"serviceState":"running"}`, nil)
	if err != nil || v.Holds {
		t.Errorf("running: %+v %v", v, err)
	}
	for _, bad := range []string{`{}`, `not json`, `{"serviceState":""}`} {
		if _, err := eval(t, KindServiceStopped, bad, nil); !errors.Is(err, monitoring.ErrUnknown) {
			t.Errorf("%s: %v", bad, err)
		}
	}
}

const (
	run = `"serviceState":"running","vmCount":4,`
	nog = `{"count":0,"vms":[]}`
)

func health(critical, lost, repl, auto, ckpt string, applies bool) string {
	a := "false"
	if applies {
		a = "true"
	}
	return `{` + run + `"critical":` + critical + `,"heartbeatLost":` + lost + `,"replicationApplies":` + a + `,"replicationCritical":` + repl +
		`,"autoStartOff":` + auto + `,"checkpoints":` + ckpt + `,"truncated":false}`
}

func group(names ...string) string {
	vms := make([]string, len(names))
	for i, n := range names {
		vms[i] = `{"id":"` + n + `","name":"` + n + `","state":"x"}`
	}
	return `{"count":` + string(rune('0'+len(names))) + `,"vms":[` + strings.Join(vms, ",") + `]}`
}

func TestGroupKindsHoldNotUnknownAndNotApplicable(t *testing.T) {
	cases := []struct {
		kind string
		data func(g string) string
	}{
		{KindVMCritical, func(g string) string { return health(g, nog, nog, nog, `{"total":0,"items":[]}`, true) }},
		{KindHeartbeatLost, func(g string) string { return health(nog, g, nog, nog, `{"total":0,"items":[]}`, true) }},
		{KindReplicationUnhealthy, func(g string) string { return health(nog, nog, g, nog, `{"total":0,"items":[]}`, true) }},
		{KindAutoStartVMOff, func(g string) string { return health(nog, nog, nog, g, `{"total":0,"items":[]}`, true) }},
	}
	for _, c := range cases {
		v, err := eval(t, c.kind, c.data(group("web1", "db1")), nil)
		if err != nil || !v.Holds || v.Value != 2 || !strings.Contains(v.Detail, "web1, db1") {
			t.Errorf("%s with two: %+v %v", c.kind, v, err)
		}
		v, err = eval(t, c.kind, c.data(nog), nil)
		if err != nil || v.Holds || v.NotApplicable {
			t.Errorf("%s with none: %+v %v", c.kind, v, err)
		}
		// A stopped service, a failed read and text that is not a result say nothing: an open alert stays as it is.
		for _, bad := range []string{`{"serviceState":"stopped"}`, `{}`, `[]`, `x`} {
			if _, err := eval(t, c.kind, bad, nil); !errors.Is(err, monitoring.ErrUnknown) {
				t.Errorf("%s on %s: %v", c.kind, bad, err)
			}
		}
	}
	// Replication does not apply to a host with no replicating VM, even if a group were filled.
	v, err := eval(t, KindReplicationUnhealthy, health(nog, nog, nog, nog, `{"total":0,"items":[]}`, false), nil)
	if err != nil || !v.NotApplicable || v.Holds {
		t.Errorf("no replication: %+v %v", v, err)
	}
}

// The text of an alert names the virtual machines and nothing else, and a long list says how many more.
func TestAlertTextNamesOnlyTheVM(t *testing.T) {
	many := Group{Count: 9, VMs: []Offender{{Name: "a"}, {Name: "b"}, {Name: "c"}, {Name: "d"}, {Name: "e"}, {Name: "f"}}}
	if got := names(many); got != "a, b, c, d, e and 4 more" {
		t.Errorf("names = %q", got)
	}
	v, _ := eval(t, KindVMCritical, health(`{"count":1,"vms":[{"id":"1d1e","name":"web1","state":"running_critical"}]}`, nog, nog, nog, `{"total":0,"items":[]}`, false), nil)
	if strings.Contains(v.Detail, "1d1e") || strings.Contains(v.Detail, "running_critical") || !strings.Contains(v.Detail, "web1") {
		t.Errorf("detail %q", v.Detail)
	}
}

func TestCheckpointOldUsesTheThreshold(t *testing.T) {
	ck := `{"total":3,"items":[` +
		`{"vmId":"a","vmName":"old","type":"standard","created":"x","ageSeconds":1300000},` + // about 15 days
		`{"vmId":"b","vmName":"mid","type":"standard","created":"x","ageSeconds":700000},` + // about 8 days
		`{"vmId":"c","vmName":"new","type":"recovery","created":"x","ageSeconds":86400}]}`
	data := health(nog, nog, nog, nog, ck, false)
	at := func(days int) monitoring.Verdict {
		v, err := eval(t, KindCheckpointOld, data, &days)
		if err != nil {
			t.Fatal(err)
		}
		return v
	}
	if v := at(7); !v.Holds || v.Value != 15 || !strings.Contains(v.Detail, "old, mid") || strings.Contains(v.Detail, "new") {
		t.Errorf("7 days: %+v", v)
	}
	if v := at(10); !v.Holds || !strings.Contains(v.Detail, "old") || strings.Contains(v.Detail, "mid") {
		t.Errorf("10 days: %+v", v)
	}
	if v := at(30); v.Holds {
		t.Errorf("30 days: %+v", v)
	}
	// Exactly at the threshold counts: "kept 7 days" holds on the seventh day.
	seven := 7
	v, err := eval(t, KindCheckpointOld, health(nog, nog, nog, nog, `{"total":1,"items":[{"vmId":"a","vmName":"x","type":"standard","created":"x","ageSeconds":604800}]}`, false), &seven)
	if err != nil || !v.Holds {
		t.Errorf("at the threshold: %+v %v", v, err)
	}
	if v, err := eval(t, KindCheckpointOld, health(nog, nog, nog, nog, `{"total":0,"items":[]}`, false), &seven); err != nil || v.Holds {
		t.Errorf("none: %+v %v", v, err)
	}
	// No threshold, or a stopped service, is unknown, never "holds".
	if _, err := eval(t, KindCheckpointOld, data, nil); !errors.Is(err, monitoring.ErrUnknown) {
		t.Errorf("no threshold: %v", err)
	}
	if _, err := eval(t, KindCheckpointOld, `{"serviceState":"stopped"}`, &seven); !errors.Is(err, monitoring.ErrUnknown) {
		t.Errorf("stopped: %v", err)
	}
}

// A heartbeat value the host does not know is no lost heartbeat: the script only reports LostCommunication, and a result that lists
// a VM under another state is judged by its group, not by the state's text.
func TestUnknownEnumValuesAreNotHeartbeatLoss(t *testing.T) {
	data := health(nog, `{"count":0,"vms":[]}`, nog, nog, `{"total":0,"items":[]}`, false)
	v, err := eval(t, KindHeartbeatLost, data, nil)
	if err != nil || v.Holds {
		t.Errorf("%+v %v", v, err)
	}
	// Enum names the script has never seen are read as text, whatever they are.
	odd := `{"serviceState":"running","vmCount":1,"critical":{"count":1,"vms":[{"id":"a","name":"n","state":"a_state_of_a_later_windows"}]},` +
		`"heartbeatLost":{"count":0,"vms":[]},"replicationApplies":false,"replicationCritical":{"count":0,"vms":[]},` +
		`"autoStartOff":{"count":0,"vms":[]},"checkpoints":{"total":0,"items":[]},"truncated":false}`
	if v, err := eval(t, KindVMCritical, odd, nil); err != nil || !v.Holds {
		t.Errorf("%+v %v", v, err)
	}
}
