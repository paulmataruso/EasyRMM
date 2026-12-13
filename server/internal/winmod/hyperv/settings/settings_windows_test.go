//go:build windows

package settings

import (
	"encoding/json"
	"os/exec"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// hostState says whether the runner has the Hyper-V tools and a running Virtual Machine Management service: the images differ.
func hostState(t *testing.T) (tools, running bool) {
	t.Helper()
	out, err := exec.Command("powershell.exe", "-NoProfile", "-NonInteractive", "-Command", //nolint:gosec // G204: fixed program and command
		"[bool](Get-Module -ListAvailable -Name Hyper-V); $s = Get-Service -Name vmms -ErrorAction SilentlyContinue; [bool]($null -ne $s -and [int]$s.Status -eq 4)").Output()
	if err != nil {
		t.Fatal(err)
	}
	f := strings.Fields(string(out))
	if len(f) != 2 {
		t.Fatalf("unexpected answer %q", out)
	}
	return f[0] == "True", f[1] == "True"
}

// A request that names no VM, or one that does not exist, is refused in the script itself, on every runner: without the tools or the
// service the environment check answers first, and with both the script refuses the empty or unknown request. None of these changes anything.
func TestSettingsScriptsRefuseOnWindows(t *testing.T) {
	tools, running := hostState(t)
	const unknown = `{"vmId":"00000000-0000-0000-0000-000000000001","vmName":"nothing","newName":"x","count":1,"startupMb":512,"secureBoot":false,"serviceId":"2497f4de-e9fa-4204-80e4-4b75c46419c0","enabled":true,"mode":"enable"}`
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		t.Run(name, func(t *testing.T) {
			for _, in := range []string{`{}`, unknown} {
				res := rolekittest.Run(t, a, in)
				if res.OK {
					t.Fatalf("%s succeeded for %s", name, in)
				}
				code := res.Error.Code
				switch {
				case !tools && code != "module_missing":
					t.Fatalf("without the tools: %s", code)
				case tools && !running && code != "hyperv_not_running":
					t.Fatalf("with the tools and no service: %s", code)
				case tools && running && code != "invalid_params" && code != "not_found":
					t.Fatalf("on a running host: %s (%s)", code, res.Error.Message)
				}
			}
		})
	}
}

// The scripts' answer is the framework's result format with a parameter list as the person's tool sends it.
func TestSettingsParametersAreJSONOnWindows(t *testing.T) {
	for _, a := range Actions() {
		b, _ := json.Marshal(map[string]string{"vmId": "x"})
		res := rolekittest.Run(t, a, string(b))
		if res.OK {
			t.Errorf("%s accepted a VM ID that is not a GUID", a.Name)
		}
	}
}
