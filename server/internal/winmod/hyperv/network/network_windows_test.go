//go:build windows

package network

import (
	"encoding/json"
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// What a script may answer on a computer that is not a configured Hyper-V host, to empty parameters. With the tools and the service a
// request that names nothing is refused as invalid_params or not_found, and the list answers.
var emptyHostCodes = map[string]bool{"module_missing": true, "hyperv_not_running": true, "os_unsupported": true, "not_found": true, "invalid_params": true}

// TestScriptsOnWindows runs every script in Windows PowerShell on empty parameters, as the agent does. A hosted runner may or may not have
// the Hyper-V tools and a running service, so the status read says what to expect: the scripts must refuse in the way that state allows
// and change nothing.
func TestScriptsOnWindows(t *testing.T) {
	var status winmod.Action
	for _, a := range core.Actions() {
		if a.Name == "hyperv.status" {
			status = a
		}
	}
	res := rolekittest.Run(t, status, `{}`)
	if !res.OK {
		t.Fatalf("status must answer without the tools: %+v", res.Error)
	}
	var st core.Status
	if err := json.Unmarshal(res.Data, &st); err != nil {
		t.Fatal(err)
	}
	tools, running := st.Tools == "present", st.ServiceState == "running"
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			if res.OK {
				if name != "switch_list" || !tools || !running {
					t.Fatalf("%s succeeded on empty parameters (tools %v, service %v)", name, tools, running)
				}
				return
			}
			code := res.Error.Code
			switch {
			case !tools && code != "module_missing":
				t.Fatalf("%s without the tools: %s", name, code)
			case tools && !running && code != "hyperv_not_running":
				t.Fatalf("%s with the tools and no service: %s", name, code)
			case !emptyHostCodes[code]:
				t.Fatalf("%s: unexpected refusal %s", name, code)
			}
		})
	}
}
