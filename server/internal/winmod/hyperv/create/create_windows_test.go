//go:build windows

package create

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// refusals a script may answer on a computer that is not a configured Hyper-V host, or with a request that is not complete: nothing is
// created on any of them.
var refused = map[string]bool{"module_missing": true, "hyperv_not_running": true, "os_unsupported": true, "invalid_params": true}

// TestScriptOnWindows runs vm_create in Windows PowerShell as the agent does, with an empty request and with one that has no operation
// ID. It must refuse before anything is written, whatever the runner has installed (the images differ): without the tools or the service
// by the module's own codes, with both because the request does not name an operation.
func TestScriptOnWindows(t *testing.T) {
	a := Actions()[0]
	for _, body := range []string{`{}`, `{"name":"x","generation":2,"cpuCount":1,"memoryStartupMB":512,"diskMode":"none"}`} {
		res := rolekittest.Run(t, a, body)
		if res.OK {
			t.Fatalf("vm_create succeeded on %s", body)
		}
		if !refused[res.Error.Code] {
			t.Fatalf("vm_create on %s: unexpected refusal %s: %s", body, res.Error.Code, res.Error.Message)
		}
	}
}
