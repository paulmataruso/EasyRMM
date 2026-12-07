package winmod

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

// What an action that opens a change must declare.
func TestCheckChange(t *testing.T) {
	opID := Param{Name: ParamOpID, Type: GUID, Required: true}
	good := Action{Name: "m.change", Params: []Param{opID}, Change: &ChangeSpec{Module: "m"}, Changes: true}
	if err := good.checkChange(); err != nil {
		t.Fatalf("a complete change action: %v", err)
	}
	if err := (Action{}).checkChange(); err != nil {
		t.Fatalf("an action with no change: %v", err)
	}
	for name, mod := range map[string]func(*Action){
		"no module":              func(a *Action) { a.Change = &ChangeSpec{} },
		"no opId":                func(a *Action) { a.Params = nil },
		"opId not required":      func(a *Action) { a.Params = []Param{{Name: ParamOpID, Type: GUID}} },
		"window not a number":    func(a *Action) { a.Params = []Param{opID, {Name: ParamWindow, Type: Bool}} },
		"also an operation":      func(a *Action) { a.Operation = "start" },
		"also a control":         func(a *Action) { a.Control = ControlResume },
		"does not change things": func(a *Action) { a.Changes = false },
	} {
		a := good
		mod(&a)
		if err := a.checkChange(); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

// A request's parameters split into the change's operation ID, its window and its specification.
func TestChangeSpecOf(t *testing.T) {
	op := uuid.New()
	in := `{"opId":"` + op.String() + `","windowSeconds":180,"displayName":"x","confirmText":"y","_clean":["a"],"enabled":true}`
	id, window, spec, sha, err := ChangeSpecOf(json.RawMessage(in), "confirmText")
	if err != nil || id != op || window != 180 {
		t.Fatalf("%v %v %d", err, id, window)
	}
	if strings.Contains(string(spec), "opId") || strings.Contains(string(spec), "windowSeconds") || strings.Contains(string(spec), "confirmText") || strings.Contains(string(spec), "_clean") {
		t.Errorf("the specification holds what it must not: %s", spec)
	}
	if !strings.Contains(string(spec), `"displayName":"x"`) || len(sha) != 64 {
		t.Errorf("spec %s sha %s", spec, sha)
	}
	// The same request with another operation ID has the same specification.
	other := strings.Replace(in, op.String(), uuid.NewString(), 1)
	if _, _, spec2, sha2, err := ChangeSpecOf(json.RawMessage(other), "confirmText"); err != nil || sha2 != sha || string(spec2) != string(spec) {
		t.Errorf("the specification depends on the operation ID: %v", err)
	}
	// No opId and no window: the defaults.
	if id, window, _, _, err := ChangeSpecOf(json.RawMessage(`{"a":1}`)); err != nil || id != uuid.Nil || window != 0 {
		t.Errorf("defaults: %v %v %d", err, id, window)
	}
	for _, bad := range []string{`{`, `{"opId":"nope"}`, `{"windowSeconds":1.5}`} {
		if _, _, _, _, err := ChangeSpecOf(json.RawMessage(bad)); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
}

func TestActionHelpers(t *testing.T) {
	a := Action{Files: []ScriptFile{{Name: "a.txt", Content: []byte("hello")}}}
	files := a.JobFiles()
	if len(files) != 1 || files[0].Name != "a.txt" || files[0].SHA256 != agentproto.HashScript("hello") {
		t.Errorf("job files: %+v", files)
	}
	if (Action{}).ShellName() != agentproto.ShellPowerShell || (Action{Shell: agentproto.ShellBash}).ShellName() != agentproto.ShellBash {
		t.Error("the shell defaults to PowerShell and follows the action")
	}
	read := Action{Permission: rbac.PermDeviceView}
	if !read.IsPlainRead() {
		t.Error("a view action that changes nothing is a plain read")
	}
	for name, a := range map[string]Action{
		"changes":     {Permission: rbac.PermDeviceView, Changes: true},
		"confirms":    {Permission: rbac.PermDeviceView, Confirm: true},
		"native":      {Permission: rbac.PermDeviceView, Native: "x"},
		"not a view":  {Permission: rbac.PermDeviceConfigure},
		"credentials": {Permission: rbac.PermDeviceView, Credential: true},
	} {
		if a.IsPlainRead() {
			t.Errorf("%s is not a plain read", name)
		}
	}
}

func TestDecodeStrict(t *testing.T) {
	var v struct {
		A int `json:"a"`
	}
	if err := DecodeStrict(json.RawMessage(`{"a":1}`), &v); err != nil || v.A != 1 {
		t.Fatalf("%v %+v", err, v)
	}
	for _, bad := range []string{`{"a":1,"b":2}`, `{"a":1} {}`, `[`} {
		if err := DecodeStrict(json.RawMessage(bad), &v); err == nil {
			t.Errorf("%s was accepted", bad)
		}
	}
}
