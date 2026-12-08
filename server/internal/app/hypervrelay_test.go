package app

import (
	"context"
	"encoding/json"
	"testing"
	"time"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/server/internal/jobs"
	"github.com/paulmataruso/easyrmm/server/internal/modules"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
)

type openCall struct {
	session uuid.UUID
	ok      bool
	code    string
}

type fakeResulter struct{ calls chan openCall }

func (f fakeResulter) RelayOpenResult(_ context.Context, s uuid.UUID, ok bool, code string) {
	f.calls <- openCall{s, ok, code}
}

func TestRelayOpenHook(t *testing.T) {
	id := uuid.New()
	params := func(v any) []byte { b, _ := json.Marshal(v); return b }
	withParams := params(map[string]string{"sessionId": id.String()})
	okData := func(ok bool, code string) json.RawMessage {
		return params(map[string]any{"ok": ok, "code": code})
	}
	action := func(m modules.Module, name string) winmod.Action { return winmod.Action{Module: m, Name: name} }
	open := action(modules.HyperV, "hyperv.relay_open")

	devOpen := action(modules.Remote, "remote.rdp_relay_open")
	cases := []struct {
		name string
		ev   jobs.WinmodResultEvent
		want *openCall
	}{
		{"the device's agent refused", jobs.WinmodResultEvent{Action: devOpen, Params: withParams, Result: &winmod.Result{OK: true, Data: okData(false, "rdp_off")}}, &openCall{id, false, "rdp_off"}},
		{"the device's relay is up", jobs.WinmodResultEvent{Action: devOpen, Params: withParams, Result: &winmod.Result{OK: true, Data: okData(true, "")}}, &openCall{id, true, ""}},
		{"the device's close", jobs.WinmodResultEvent{Action: action(modules.Remote, "remote.rdp_relay_close"), Params: withParams, Result: &winmod.Result{}}, nil},
		{"another module's action", jobs.WinmodResultEvent{Action: action(modules.Module("firewall"), "firewall.relay_open"), Params: withParams, Result: &winmod.Result{OK: true}}, nil},
		{"another Hyper-V action", jobs.WinmodResultEvent{Action: action(modules.HyperV, "hyperv.relay_close"), Params: withParams, Result: &winmod.Result{}}, nil},
		{"parameters that are not JSON", jobs.WinmodResultEvent{Action: open, Params: []byte("x"), Result: &winmod.Result{}}, nil},
		{"no session ID", jobs.WinmodResultEvent{Action: open, Params: params(map[string]string{}), Result: &winmod.Result{}}, nil},
		{"no result", jobs.WinmodResultEvent{Action: open, Params: withParams}, nil},
		{"the agent refused", jobs.WinmodResultEvent{Action: open, Params: withParams, Result: &winmod.Result{Error: &winmod.ResultError{Code: "target_not_vm_address"}}}, &openCall{id, false, "target_not_vm_address"}},
		{"the relay reported a refusal in its data", jobs.WinmodResultEvent{Action: open, Params: withParams, Result: &winmod.Result{OK: true, Data: okData(false, "vm_not_running")}}, &openCall{id, false, "vm_not_running"}},
		{"the relay is up", jobs.WinmodResultEvent{Action: open, Params: withParams, Result: &winmod.Result{OK: true, Data: okData(true, "")}}, &openCall{id, true, ""}},
		{"data that is not JSON counts as a success", jobs.WinmodResultEvent{Action: open, Params: withParams, Result: &winmod.Result{OK: true, Data: json.RawMessage("x")}}, &openCall{id, true, ""}},
	}
	for _, c := range cases {
		f := fakeResulter{calls: make(chan openCall, 1)}
		if err := relayOpenHook(f)(context.Background(), nil, c.ev); err != nil {
			t.Fatalf("%s: %v", c.name, err)
		}
		select {
		case got := <-f.calls:
			if c.want == nil || got != *c.want {
				t.Errorf("%s: called with %+v, want %+v", c.name, got, c.want)
			}
		case <-time.After(150 * time.Millisecond):
			if c.want != nil {
				t.Errorf("%s: the relay was not told", c.name)
			}
		}
	}
}

func TestWinmodAction(t *testing.T) {
	for in, want := range map[string]string{
		"relay_open":             "hyperv.relay_open",
		"relay_close":            "hyperv.relay_close",
		"remote.rdp_relay_open":  "remote.rdp_relay_open",
		"remote.rdp_relay_close": "remote.rdp_relay_close",
	} {
		if got := winmodAction(in); got != want {
			t.Errorf("%s: %s, want %s", in, got, want)
		}
	}
}
