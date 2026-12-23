package winmod

import (
	"encoding/json"
	"testing"
	"time"

	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/server/internal/apperr"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/rbac"
)

func opAction(edit func(*Action)) Action {
	script := "param()\n"
	a := Action{
		Module: modules.HyperV, Name: "hyperv.t_op", Label: "t", Version: 1, Script: script, ScriptSHA256: agentproto.HashScript(script),
		Permission: rbac.PermHyperVOperate, Timeout: 60, Keep: time.Hour, Decode: Typed[struct{}](), Changes: true, Confirm: true, Subject: "vmName",
		Operation: "write",
		Params:    []Param{{Name: "opId", Type: GUID, Required: true}, {Name: "vmName", Type: Name}},
	}
	edit(&a)
	return a
}

// A caller that sends a parameter whose name starts with an underscore gets 422 reserved_parameter, for every action:
// those are the server's (_reserved, _hold, _registeredVmIds), added after validation and before signing.
func TestServerOnlyParametersCannotBeSent(t *testing.T) {
	a := opAction(func(*Action) {})
	for _, name := range []string{ParamReserved, ParamHold, ParamRegisteredIDs, ParamCredentialKey, "_other"} {
		_, err := a.Validate(json.RawMessage(`{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","vmName":"x","` + name + `":{}}`))
		e, ok := apperr.As(err)
		if !ok || e.Kind != apperr.KindInvalid || e.Code != ReservedParameterCode {
			t.Errorf("%s: %v", name, err)
		}
	}
	if _, err := a.Validate(json.RawMessage(`{"opId":"3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22","vmName":"x"}`)); err != nil {
		t.Errorf("a plain request: %v", err)
	}
}

func TestOperationActionsAreHeldToTheirShape(t *testing.T) {
	if _, err := NewCatalog(opAction(func(*Action) {})); err != nil {
		t.Fatal(err)
	}
	for name, edit := range map[string]func(*Action){
		"no opId":             func(a *Action) { a.Params = []Param{{Name: "vmName", Type: Name}} },
		"an optional opId":    func(a *Action) { a.Params[0].Required = false },
		"opId of a bad type":  func(a *Action) { a.Params[0].Type = Name },
		"a read":              func(a *Action) { a.Changes, a.Confirm, a.Subject = false, false, ""; a.Freshness = time.Minute },
		"a parameter with _":  func(a *Action) { a.Params = append(a.Params, Param{Name: "_reserved", Type: Text}) },
		"a bad kind":          func(a *Action) { a.Operation = "Write It" },
		"reserve, no kind":    func(a *Action) { a.Operation = ""; a.Reserve = func(map[string]any) []Reservation { return nil } },
		"no hold, no kind":    func(a *Action) { a.Operation = ""; a.NoHold = true },
		"a control operation": func(a *Action) { a.Control = ControlResume },
	} {
		if _, err := NewCatalog(opAction(edit)); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
}

// A pair's half (ADR-0115 section 1.2) starts an operation, says its role and the other half's kind, takes the other half's opId and the
// other host as required GUIDs, and binds only parameters it declares.
func TestPairHalvesAreHeldToTheirShape(t *testing.T) {
	half := func(edit func(*Action)) Action {
		return opAction(func(a *Action) {
			a.Operation = "migrate_receive"
			a.Params = append(a.Params, Param{Name: ParamPairOpID, Type: GUID, Required: true}, Param{Name: ParamPeerDeviceID, Type: GUID, Required: true},
				Param{Name: "vmId", Type: GUID, Required: true})
			a.Pair = &PairSpec{Role: PairReceive, Partner: "migrate_send", Bind: []string{"vmId"}}
			edit(a)
		})
	}
	if _, err := NewCatalog(half(func(*Action) {})); err != nil {
		t.Fatal(err)
	}
	if _, err := NewCatalog(half(func(a *Action) {
		a.Name, a.Operation, a.Pair.Role, a.Pair.Partner = "hyperv.t_send", "migrate_send", PairSend, "migrate_receive"
	})); err != nil {
		t.Fatal(err)
	}
	for name, edit := range map[string]func(*Action){
		"no operation":          func(a *Action) { a.Operation = "" },
		"a control":             func(a *Action) { a.Control = ControlPairEnd },
		"no role":               func(a *Action) { a.Pair.Role = "" },
		"a bad role":            func(a *Action) { a.Pair.Role = "relay" },
		"no partner":            func(a *Action) { a.Pair.Partner = "" },
		"itself as partner":     func(a *Action) { a.Pair.Partner = a.Operation },
		"no pairOpId":           func(a *Action) { a.Params = slicesWithout(a.Params, ParamPairOpID) },
		"an optional pairOpId":  func(a *Action) { a.Params[2].Required = false },
		"a pairOpId not a GUID": func(a *Action) { a.Params[2].Type = Text },
		"no peerDeviceId":       func(a *Action) { a.Params = slicesWithout(a.Params, ParamPeerDeviceID) },
		"binding an unknown":    func(a *Action) { a.Pair.Bind = []string{"path"} },
	} {
		if _, err := NewCatalog(half(edit)); err == nil {
			t.Errorf("%s was accepted", name)
		}
	}
	if _, err := NewCatalog(opAction(func(a *Action) { a.Operation, a.Control = "", ControlPairEnd; a.Confirm, a.Subject = false, "" })); err != nil {
		t.Errorf("op_pair_end is a known control: %v", err)
	}
}

func slicesWithout(ps []Param, name string) []Param {
	var out []Param
	for _, p := range ps {
		if p.Name != name {
			out = append(out, p)
		}
	}
	return out
}
