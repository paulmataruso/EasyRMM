package checkpoints

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"os"
	"strings"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
)

const (
	vmID = "e6ed6ed9-1b15-4fac-9e7a-b443ea5dc3cf"
	cpID = "5c1d9f0e-0b6a-4a1c-8f55-0e6a1c3f2d10"
	opID = "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22"
)

// The drops name core's reads, so the catalog is built with core's.
func catalog(t *testing.T) *winmod.Catalog {
	t.Helper()
	c, err := winmod.NewCatalog(append(core.Actions(), Actions()...)...)
	if err != nil {
		t.Fatal(err)
	}
	return c
}

// ADR-0099 section 4 and the WP-CK brief: tier, permission, timeout, wait, operation kind, EndsVM and drops of each action.
func TestCatalogueTable(t *testing.T) {
	type row struct {
		perm            rbac.Permission
		timeout         int
		wait, fresh     time.Duration
		confirm, stepUp bool
		changes         bool
		subject, kind   string
		endsVM          bool
	}
	const m = time.Minute
	want := map[string]row{
		"checkpoint_list":   {rbac.PermHyperVView, 120, 0, m, false, false, false, "", "", false},
		"checkpoint_create": {rbac.PermHyperVOperate, 120, 5 * m, 0, false, false, true, "", KindJob, false},
		"checkpoint_rename": {rbac.PermHyperVOperate, 60, 5 * m, 0, false, false, true, "", "", false},
		"checkpoint_delete": {rbac.PermHyperVDestroy, 120, 2 * m, 0, true, true, true, "checkpointName", KindJob, false},
		"checkpoint_apply":  {rbac.PermHyperVDestroy, 180, 2 * m, 0, true, true, true, "checkpointName", KindApply, true},
	}
	acts := Actions()
	if len(acts) != len(want) {
		t.Fatalf("%d actions, want %d", len(acts), len(want))
	}
	c := catalog(t)
	for name, w := range want {
		a, ok := c.Lookup("hyperv." + name)
		if !ok {
			t.Errorf("no action %s", name)
			continue
		}
		if a.Permission != w.perm || a.Timeout != w.timeout || a.NeedsConfirm() != w.confirm || a.NeedsStepUp() != w.stepUp ||
			a.Subject != w.subject || a.Freshness != w.fresh || a.Operation != w.kind || a.EndsVM != w.endsVM || a.Changes != w.changes {
			t.Errorf("%s: %+v", name, a)
		}
		if w.changes && (a.Wait != w.wait || a.Guard == nil || len(a.Invalidates) != 4) {
			t.Errorf("%s: wait %v guard %v drops %v", name, a.Wait, a.Guard != nil, a.Invalidates)
		}
		if w.kind != "" && (a.NoHold || a.Registered || a.Reserve != nil) {
			t.Errorf("%s: an operation that holds restarts, deletes no file and reserves nothing: %+v", name, a)
		}
		if a.IsNative() || a.Sensitive || a.Module != "hyperv" {
			t.Errorf("%s: native=%v sensitive=%v", name, a.IsNative(), a.Sensitive)
		}
	}
}

// Every writing operation takes a required opId; every change names the VM by ID and name.
func TestParameters(t *testing.T) {
	for _, a := range Actions() {
		names := map[string]winmod.Param{}
		for _, p := range a.Params {
			names[p.Name] = p
		}
		if _, ok := names["vmId"]; !ok {
			t.Errorf("%s has no vmId", a.Name)
		}
		if a.Operation != "" && !names["opId"].Required {
			t.Errorf("%s: an operation needs a required opId", a.Name)
		}
		if a.Changes && names["vmName"].Name == "" {
			t.Errorf("%s: a change names the VM", a.Name)
		}
	}
}

func params(t *testing.T, name string, raw string) (*winmod.Checked, error) {
	t.Helper()
	a, ok := catalog(t).Lookup("hyperv." + name)
	if !ok {
		t.Fatalf("no action %s", name)
	}
	return a.Validate(json.RawMessage(raw))
}

// Hyper-V's own default checkpoint names hold colons and slashes, so the subject takes them; a new name never does.
func TestNames(t *testing.T) {
	good := `{"vmId":"` + vmID + `","vmName":"web 1","checkpointId":"` + cpID + `","checkpointName":"web 1 - (12/12/2026 - 10:00:00 AM)","opId":"` + opID + `"}`
	for _, n := range []string{"checkpoint_delete", "checkpoint_apply"} {
		if _, err := params(t, n, good); err != nil {
			t.Errorf("%s: %v", n, err)
		}
	}
	bad := `{"vmId":"` + vmID + `","vmName":"web 1","checkpointId":"` + cpID + `","newName":"a/b"}`
	if _, err := params(t, "checkpoint_rename", bad); err == nil {
		t.Error("a rename to a name with a slash was accepted")
	}
	ok := `{"vmId":"` + vmID + `","vmName":"web 1","checkpointId":"` + cpID + `","newName":"EasyRMM 2026-12-12 10-30"}`
	if _, err := params(t, "checkpoint_rename", ok); err != nil {
		t.Error(err)
	}
	// the name of a new checkpoint is optional
	if _, err := params(t, "checkpoint_create", `{"vmId":"`+vmID+`","vmName":"web 1","opId":"`+opID+`"}`); err != nil {
		t.Error(err)
	}
	if _, err := params(t, "checkpoint_create", `{"vmId":"`+vmID+`","vmName":"web 1","name":"a:b","opId":"`+opID+`"}`); err == nil {
		t.Error("a colon in a new name was accepted")
	}
	if _, err := params(t, "checkpoint_create", `{"vmId":"`+vmID+`","vmName":"web 1"}`); err == nil {
		t.Error("an operation without opId was accepted")
	}
}

// A client may not send the server's own parameters.
func TestReservedParameters(t *testing.T) {
	for _, extra := range []string{`"_hold":{}`, `"_reserved":{}`, `"_registeredVmIds":[]`} {
		raw := `{"vmId":"` + vmID + `","vmName":"web 1","opId":"` + opID + `",` + extra + `}`
		if _, err := params(t, "checkpoint_create", raw); err == nil {
			t.Errorf("%s was accepted", extra)
		}
	}
}

// The results decode strictly as their types: a start result with the low-space warning, a list, and the rename's change.
func TestResultsDecode(t *testing.T) {
	c := catalog(t)
	feed := func(name, data string) error {
		a, _ := c.Lookup("hyperv." + name)
		_, err := a.Decode(json.RawMessage(data))
		return err
	}
	if err := feed("checkpoint_create", `{"opId":"`+opID+`","jobId":null,"state":"starting","revision":1,"epoch":1,"alreadyStarted":false,"lowSpace":true}`); err != nil {
		t.Error(err)
	}
	if err := feed("checkpoint_apply", `{"opId":"`+opID+`","jobId":null,"state":"starting","revision":1,"epoch":1,"alreadyStarted":true}`); err != nil {
		t.Error(err)
	}
	if err := feed("checkpoint_delete", `{"opId":"`+opID+`","extra":1}`); err == nil {
		t.Error("an unknown field was accepted")
	}
	list := `{"vmId":"` + vmID + `","checkpointType":"production","now":"` + cpID + `","total":1,"truncated":false,"items":[{"id":"` + cpID + `","name":"a","parentId":"","type":"standard","created":"2026-12-12T10:00:00Z"}]}`
	if err := feed("checkpoint_list", list); err != nil {
		t.Error(err)
	}
	if err := feed("checkpoint_rename", `{"done":true,"old":"{\"name\":\"a\"}","new":"{\"name\":\"b\"}"}`); err != nil {
		t.Error(err)
	}
}

// Every script is pinned, runs the runner for the operations (and only those) and refuses a request with no VM.
func TestScriptsAreWhatTheCatalogPins(t *testing.T) {
	b, err := os.ReadFile("src/steps.psm1")
	if err != nil {
		t.Fatal(err)
	}
	steps := string(b)
	sum := sha256.Sum256(b)
	stepsSha := hex.EncodeToString(sum[:])
	for _, a := range Actions() {
		short := strings.TrimPrefix(a.Name, "hyperv.")
		if src.Pins[short] != a.ScriptSHA256 || a.ScriptSHA256 == "" {
			t.Errorf("%s is not pinned", a.Name)
		}
		hasRunner := strings.Contains(a.Script, "$HvRunText")
		if hasRunner != (a.Operation != "") {
			t.Errorf("%s: runner embedded %v, operation %q", a.Name, hasRunner, a.Operation)
		}
		if a.Operation != "" && !strings.Contains(steps, "function Invoke-Step-"+a.Operation+"-") {
			t.Errorf("%s: the steps file has no steps of kind %s", a.Name, a.Operation)
		}
		if a.Operation != "" && !strings.Contains(a.Script, "$HvStepsSha = '"+stepsSha+"'") {
			t.Errorf("%s embeds another steps file than src/steps.psm1", a.Name)
		}
		if a.Changes && !strings.Contains(a.Script, "Assert-VmChangeable") {
			t.Errorf("%s does not refuse a clustered or shielded VM", a.Name)
		}
	}
}

// The scripts do not read the environment or reach another computer.
func TestScriptsStayOnTheHost(t *testing.T) {
	for _, a := range Actions() {
		if agentproto.HashScript(a.Script) != a.ScriptSHA256 {
			t.Errorf("%s: run gen.sh and review pins.go", a.Name)
		}
		for _, bad := range []string{"$env:", "-ComputerName", "-CimSession", "-AsJob"} {
			if strings.Contains(a.Script, bad) {
				t.Errorf("%s contains %s", a.Name, bad)
			}
		}
	}
	entries, err := scriptFS.ReadDir("scripts")
	if err != nil || len(entries) != len(Actions()) || len(pins) != len(entries) {
		t.Errorf("%d scripts, %d actions, %d pins (%v)", len(entries), len(Actions()), len(pins), err)
	}
}
