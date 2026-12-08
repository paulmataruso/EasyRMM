package agentinstall

import (
	"context"
	"encoding/json"
	"errors"
	"net/netip"
	"reflect"
	"strings"
	"testing"

	"github.com/google/uuid"

	"github.com/paulmataruso/easyrmm/agent/hvrelay"
	"github.com/paulmataruso/easyrmm/agent/hvssh"
	"github.com/paulmataruso/easyrmm/internal/agentproto"
	"github.com/paulmataruso/easyrmm/internal/hvaccess"
	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/install"
)

// noHost is a host that knows nothing: a handler that got past its strict decoding stops at the proof of the address, with some
// refusal other than bad_params.
type noHost struct{}

func (noHost) Snapshot(context.Context, string) (hvrelay.Snapshot, error) {
	return hvrelay.Snapshot{}, errors.New("no host in this test")
}
func (noHost) Neighbors(context.Context) ([]hvrelay.Neighbor, error) { return nil, nil }
func (noHost) Resolve(context.Context, netip.Addr, netip.Addr)       {}

// TestServerParamsPassTheAgentsStrictDecoder runs the real parameter builders of the check, start and clean-up of both guest systems
// through the server's own action validation and, for Linux, through the agent's real handlers. The agent refuses a field its struct
// does not have, so a field added on one side only fails here, not on a host (the rc.33 proof: every Linux install ended bad_params
// because the start carried vmName).
func TestServerParamsPassTheAgentsStrictDecoder(t *testing.T) {
	actions := map[string]winmod.Action{}
	for _, a := range install.Actions() {
		actions[a.Name] = a
	}
	vm := &vmInfo{id: strings.ToLower(uuid.NewString()), name: "hv-test"}
	id := uuid.New()
	addr := Address{URL: "https://easyrmm.example.test", KeyPin: strings.Repeat("ab", 32), CurlPin: "sha256//" + strings.Repeat("A", 43) + "="}
	acct := Account{User: "root", Password: hvaccess.Secret("pw-value")}
	ssh := &SSH{Address: "10.77.0.12", Port: 2222, HostKey: "SHA256:" + strings.Repeat("A", 43), PrivateKey: hvaccess.Secret("a2V5"),
		KeyPassphrase: hvaccess.Secret("pass"), SudoPassword: hvaccess.Secret("sudo")}
	inst := &Install{ID: id, VMID: vm.id, VMName: vm.name}

	type built struct {
		name   string
		action string
		params map[string]any
	}
	var all []built
	for _, os := range []string{hvaccess.GuestOSWindows, hvaccess.GuestOSLinux} {
		a, p := checkParams(os, vm.id, addr, "https://easypatch.example.test https://mesh.example.test:4443", acct, ssh)
		all = append(all, built{os + " check", a, p})
		a, p = startParams(os, vm, id, addr, acct, ssh, strings.Repeat("t", 40))
		all = append(all, built{os + " start", a, p})
		inst.OS = os
		a, p = cleanupParams(inst, acct, ssh)
		all = append(all, built{os + " clean-up", a, p})
	}
	handlers := hvssh.NewManager(hvssh.Config{Host: noHost{}}).Handlers()
	for _, b := range all {
		raw, err := json.Marshal(b.params)
		if err != nil {
			t.Fatal(err)
		}
		act, ok := actions[b.action]
		if !ok {
			t.Fatalf("%s: the server has no action %q", b.name, b.action)
		}
		if _, err := act.Validate(raw); err != nil {
			t.Errorf("%s: the server's own action refuses its parameters: %v", b.name, err)
		}
		h, native := handlers[b.action]
		if !native {
			continue // a Windows action: its parameters are the validated list above
		}
		out := h(context.Background(), raw)
		i := strings.Index(out, "{")
		if i < 0 || !strings.HasPrefix(out, agentproto.NativeResultPrefix) {
			t.Fatalf("%s: the agent's answer is not a native result: %q", b.name, out)
		}
		var res struct {
			Error struct{ Code string } `json:"error"`
		}
		if err := json.Unmarshal([]byte(out[i:]), &res); err != nil {
			t.Fatal(err)
		}
		if res.Error.Code == "bad_params" {
			t.Errorf("%s: the agent's strict decoder refused the server's parameters", b.name)
		}
	}
}

// TestEveryNativeParameterIsInTheContract is the other direction: a parameter a native action of the server declares must be a field of
// the contract struct the agent decodes into.
func TestEveryNativeParameterIsInTheContract(t *testing.T) {
	structs := map[string]any{
		hvaccess.ActionVMAgentSSHProbe:        hvaccess.VMAgentSSHProbeParams{},
		hvaccess.ActionVMAgentSSHPreflight:    hvaccess.VMAgentSSHPreflightParams{},
		hvaccess.ActionVMAgentInstallSSHStart: hvaccess.VMAgentInstallSSHStartParams{},
		hvaccess.ActionVMAgentSSHCleanup:      hvaccess.VMAgentSSHCleanupParams{},
	}
	seen := 0
	for _, a := range install.Actions() {
		if !a.IsNative() {
			continue
		}
		st, ok := structs[strings.TrimPrefix(a.Name, "hyperv.")]
		if !ok {
			t.Errorf("%s: no contract struct is listed for it in this test", a.Name)
			continue
		}
		seen++
		fields := map[string]bool{}
		rt := reflect.TypeOf(st)
		for i := 0; i < rt.NumField(); i++ {
			fields[strings.Split(rt.Field(i).Tag.Get("json"), ",")[0]] = true
		}
		for _, p := range a.Params {
			if !fields[p.Name] {
				t.Errorf("%s: parameter %q is not in the contract, so the agent's strict decoder would refuse it", a.Name, p.Name)
			}
		}
	}
	if seen != len(structs) {
		t.Errorf("checked %d native actions, expected %d", seen, len(structs))
	}
}
