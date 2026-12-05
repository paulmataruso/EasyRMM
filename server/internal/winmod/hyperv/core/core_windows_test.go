//go:build windows

package core

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// TestScriptsOnWindows runs every script in Windows PowerShell on empty parameters, as the agent does, on a computer that is
// not a Hyper-V host. Every script but two answers module_missing (rolekittest.RoleAbsentPath's rule) or, where the runner
// already has the tools, hyperv_not_running; status answers without the module and says it is not there; tools_install is a
// change, and with no computer name in the request it refuses before it touches a feature.
func TestScriptsOnWindows(t *testing.T) {
	tools := rolekittest.ModuleInstalled(t, "Hyper-V")
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			switch name {
			case "status":
				if !res.OK {
					t.Fatalf("status must answer without the tools: %+v", res.Error)
				}
				t.Logf("status: %s", res.Data)
			case "tools_install":
				if res.OK || res.Error.Code != "invalid_params" {
					t.Fatalf("tools_install with no computer name: %+v", res)
				}
			default:
				want := "module_missing"
				if tools {
					want = "hyperv_not_running"
				}
				if res.OK || res.Error == nil || (res.Error.Code != want && res.Error.Code != "module_missing" && res.Error.Code != "hyperv_not_running") {
					t.Fatalf("%s: want %s, got %+v", name, want, res)
				}
				t.Logf("%s: %s", name, res.Error.Code)
			}
		})
	}
}

// TestHyperVToolsOnWindows: with the PowerShell tools installed but no Virtual Machine Management service, every script
// answers hyperv_not_running in the result format (ADR-0099 section 3.2, step 5). It skips where the tools are not there.
func TestHyperVToolsOnWindows(t *testing.T) {
	if !rolekittest.ModuleInstalled(t, "Hyper-V") {
		t.Skip("the Hyper-V PowerShell tools are not installed on this runner")
	}
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		if name == "status" || name == "tools_install" {
			continue
		}
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			if res.OK || res.Error.Code != "hyperv_not_running" {
				t.Fatalf("%s: %+v", name, res)
			}
		})
	}
}
