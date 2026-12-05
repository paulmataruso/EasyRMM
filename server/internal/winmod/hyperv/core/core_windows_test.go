//go:build windows

package core

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// refusals a script may answer on a computer that is not a configured Hyper-V host, with empty parameters.
var offHostCodes = map[string]bool{"module_missing": true, "hyperv_not_running": true, "os_unsupported": true, "not_found": true}

// hostState runs status, which answers without the tools, and says what the runner is.
func hostState(t *testing.T) (tools, serviceRunning bool) {
	t.Helper()
	var status winmod.Action
	for _, a := range Actions() {
		if a.Name == "hyperv.status" {
			status = a
		}
	}
	res := rolekittest.Run(t, status, `{}`)
	if !res.OK {
		t.Fatalf("status must answer without the tools: %+v", res.Error)
	}
	var st Status
	if err := json.Unmarshal(res.Data, &st); err != nil {
		t.Fatal(err)
	}
	t.Logf("status on the runner: %s", res.Data)
	return st.Tools == "present", st.ServiceState == "running"
}

// TestScriptsOnWindows runs every script in Windows PowerShell on empty parameters, as the agent does. A hosted runner may
// or may not have the Hyper-V tools and a running service (the images differ), so what is asserted is what status says
// about it: without the tools every script but two answers module_missing; with the tools and no service, hyperv_not_running;
// with both, a read answers in the result format (an empty host) or refuses an empty request. status answers without the
// module; tools_install is a change, and with no computer name in the request it refuses before it touches a feature.
func TestScriptsOnWindows(t *testing.T) {
	tools, running := hostState(t)
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			switch name {
			case "status":
				if !res.OK {
					t.Fatalf("status: %+v", res.Error)
				}
			case "tools_install":
				if res.OK || res.Error.Code != "invalid_params" {
					t.Fatalf("tools_install with no computer name: %+v", res)
				}
			default:
				if res.OK {
					if !tools || !running {
						t.Fatalf("%s succeeded without the tools or the service", name)
					}
					return
				}
				code := res.Error.Code
				switch {
				case !tools && code != "module_missing":
					t.Fatalf("%s without the tools: %s", name, code)
				case tools && !running && code != "hyperv_not_running":
					t.Fatalf("%s with the tools and no service: %s", name, code)
				case !offHostCodes[code]:
					t.Fatalf("%s: unexpected refusal %s", name, code)
				}
			}
		})
	}
}

// TestHyperVToolsOnWindows: with the PowerShell tools installed but no Virtual Machine Management service, every script
// answers hyperv_not_running in the result format (ADR-0099 section 3.2, step 5). It skips where that is not the runner.
func TestHyperVToolsOnWindows(t *testing.T) {
	tools, running := hostState(t)
	if !tools || running {
		t.Skip("this runner does not have the tools without the service")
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

// TestHostPathsOnWindows: the file browser refuses the folders EasyRMM never uses, and a path a cmdlet could read as a
// pattern, in the script itself (the server's checks come first, but the script checks again).
func TestHostPathsOnWindows(t *testing.T) {
	tools, running := hostState(t)
	if !tools || !running {
		t.Skip("the browser needs the tools and the service")
	}
	var browse winmod.Action
	for _, a := range Actions() {
		if a.Name == "hyperv.host_browse" {
			browse = a
		}
	}
	for path, want := range map[string]string{
		`C:\Windows\System32`: "path_refused", `C:\Program Files\x`: "path_refused", `C:\PROGRA~1`: "path_refused",
		`C:\a[1]`: "path_refused", `C:\ProgramData\EasyRMM\x`: "path_refused", `C:\ProgramData\Microsoft\x`: "path_refused",
		`\\srv\share`: "path_refused", `C:\EasyRMM-no-such-folder-xyz`: "not_found",
	} {
		b, _ := json.Marshal(map[string]string{"path": path})
		res := rolekittest.Run(t, browse, string(b))
		if res.OK || res.Error.Code != want {
			t.Errorf("%s: want %s, got %+v", path, want, res)
		}
	}
}
