//go:build windows

package host

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// state runs core's status, which answers without the tools, and says what the runner is.
func state(t *testing.T) (tools, running bool) {
	t.Helper()
	for _, a := range core.Actions() {
		if a.Name != "hyperv.status" {
			continue
		}
		res := rolekittest.Run(t, a, `{}`)
		if !res.OK {
			t.Fatalf("status must answer without the tools: %+v", res.Error)
		}
		var st core.Status
		if err := json.Unmarshal(res.Data, &st); err != nil {
			t.Fatal(err)
		}
		return st.Tools == "present", st.ServiceState == "running"
	}
	t.Fatal("no status action")
	return false, false
}

// TestScriptsOnWindows runs every script in Windows PowerShell on an empty request, as the agent does, on a computer that may or may not
// have the Hyper-V tools and a running service: it refuses by what the computer is (module_missing, hyperv_not_running), never by
// accident, and on a real host an empty request is invalid_params (host_set, service_restart) or an answer (health). Nothing is changed:
// no request here names a computer.
func TestScriptsOnWindows(t *testing.T) {
	tools, running := state(t)
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			switch {
			case !tools:
				if res.OK || res.Error.Code != "module_missing" {
					t.Fatalf("%s without the tools: %+v", name, res)
				}
			case !running:
				if res.OK || res.Error.Code != "hyperv_not_running" {
					t.Fatalf("%s with the tools and no service: %+v", name, res)
				}
			case name == "health":
				if !res.OK {
					t.Fatalf("health on a running host: %+v", res.Error)
				}
				var h Health
				if err := json.Unmarshal(res.Data, &h); err != nil || h.ServiceState != "running" {
					t.Fatalf("health: %v %s", err, res.Data)
				}
			default:
				if res.OK || res.Error.Code != "invalid_params" {
					t.Fatalf("%s with no computer named: %+v", name, res)
				}
			}
		})
	}
}
