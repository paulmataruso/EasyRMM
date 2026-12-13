//go:build windows

package core

import (
	"context"
	"encoding/json"
	"os"
	"os/exec"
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
// module; tools_install and host_enhanced_session are changes, and with no computer name in the request they refuse before they touch a feature or a setting.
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
			case "tools_install", "host_enhanced_session":
				if res.OK || res.Error.Code != "invalid_params" {
					t.Fatalf("%s with no computer name: %+v", name, res)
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

// refusals a read may answer with empty parameters on a running Hyper-V host: the request is empty, so asking for one object
// or one folder gives one of these, or the read succeeds (a list).
var emptyRequestCodes = map[string]bool{"invalid_params": true, "not_found": true, "path_refused": true}

// TestHyperVToolsOnWindows: with the PowerShell tools installed, every script answers in the result format. Which answer
// depends on the Virtual Machine Management service. The hosted runner image has the role installed and the service
// running, so there a script must get past the environment checks (never module_missing, hyperv_not_running or
// os_unsupported) and answer the empty request itself; with the tools and no service (TestHyperVToolsNoServiceOnWindows
// stops it) every script answers hyperv_not_running. It skips only on an image without the tools, where
// TestScriptsOnWindows asserts module_missing.
func TestHyperVToolsOnWindows(t *testing.T) {
	tools, running := hostState(t)
	if !tools {
		t.Skip("this image does not have the Hyper-V tools; TestScriptsOnWindows asserts module_missing")
	}
	t.Logf("the runner has the tools; the Virtual Machine Management service is running: %v", running)
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		if name == "status" || name == "tools_install" {
			continue
		}
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			if !running {
				if res.OK || res.Error.Code != "hyperv_not_running" {
					t.Fatalf("%s with no service: %+v", name, res)
				}
				return
			}
			if res.OK {
				t.Logf("%s answered ok: %s", name, res.Data)
				return
			}
			t.Logf("%s refused with %s", name, res.Error.Code)
			if !emptyRequestCodes[res.Error.Code] {
				t.Fatalf("%s on a running host answered %s (%s), not an answer to an empty request", name, res.Error.Code, res.Error.Message)
			}
		})
	}
}

// TestHyperVToolsNoServiceOnWindows: the tools with no Virtual Machine Management service, which the hosted runner only has
// when the test stops the service. The workflow sets EASYRMM_HYPERV_STOP_VMMS=1 for it (it needs an administrator and a
// computer where no VM runs); without the variable it skips, and with it set a computer that cannot run the test fails it.
// The service is started again when the test ends.
func TestHyperVToolsNoServiceOnWindows(t *testing.T) {
	if os.Getenv("EASYRMM_HYPERV_STOP_VMMS") != "1" {
		t.Skip("EASYRMM_HYPERV_STOP_VMMS is not set: this test stops the Virtual Machine Management service")
	}
	tools, running := hostState(t)
	if !tools || !running {
		t.Fatalf("EASYRMM_HYPERV_STOP_VMMS is set, but the runner has tools=%v and a running service=%v", tools, running)
	}
	ps := func(cmd string) {
		t.Helper()
		out, err := exec.CommandContext(context.Background(), "powershell.exe", "-NoProfile", "-NonInteractive", "-Command", cmd).CombinedOutput() //nolint:gosec // G204: fixed program, fixed commands
		if err != nil {
			t.Fatalf("%s: %v\n%s", cmd, err, out)
		}
	}
	t.Cleanup(func() { ps("Start-Service -Name vmms -ErrorAction Stop") })
	ps("Stop-Service -Name vmms -Force -ErrorAction Stop")
	if _, running := hostState(t); running {
		t.Fatal("the service is still running after Stop-Service")
	}
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		if name == "status" || name == "tools_install" {
			continue
		}
		t.Run(name, func(t *testing.T) {
			req := `{}`
			if name == "host_enhanced_session" {
				// A change refuses an empty request before anything else: given a whole one, the refusal must come from the
				// stopped service, before the setting is read or changed.
				req = `{"device":"ci-runner","enabled":false}`
			}
			res := rolekittest.Run(t, a, req)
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
		`\\srv\share`: "path_refused", `C:\NoSuchFolderXyz`: "not_found",
	} {
		b, _ := json.Marshal(map[string]string{"path": path})
		res := rolekittest.Run(t, browse, string(b))
		if res.OK || res.Error.Code != want {
			t.Errorf("%s: want %s, got %+v", path, want, res)
		}
	}
}
