//go:build windows

package storage

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/hyperv/core"
	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// hostState says whether the runner has the Hyper-V tools and a running Virtual Machine Management service (core's status answers
// without them), as core's own Windows test asks.
func hostState(t *testing.T) (tools, running bool) {
	t.Helper()
	for _, a := range core.Actions() {
		if a.Name != "hyperv.status" {
			continue
		}
		res := rolekittest.Run(t, a, `{}`)
		if !res.OK {
			t.Fatalf("status must answer without the tools: %+v", res.Error)
		}
		s := string(res.Data)
		return strings.Contains(s, `"tools":"present"`), strings.Contains(s, `"serviceState":"running"`)
	}
	t.Fatal("no status action")
	return false, false
}

// TestScriptsOnWindows runs every script in Windows PowerShell on an empty request, as the agent does. Without the tools every script
// answers module_missing; with the tools and no service, hyperv_not_running; with both, a script answers in the result format: a list
// answers, and every other script refuses an empty request with invalid_params, and never with anything else. No script starts an
// operation or changes a disk without its parameters.
func TestScriptsOnWindows(t *testing.T) {
	tools, running := hostState(t)
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			if res.OK {
				if !tools || !running || name != "vhd_list" {
					t.Fatalf("%s succeeded on an empty request (tools %v, running %v)", name, tools, running)
				}
				return
			}
			code := res.Error.Code
			switch {
			case !tools && code != "module_missing":
				t.Fatalf("%s without the tools: %s", name, code)
			case tools && !running && code != "hyperv_not_running":
				t.Fatalf("%s with the tools and no service: %s", name, code)
			case tools && running && code != "invalid_params":
				t.Fatalf("%s on an empty request: %s (%s)", name, code, res.Error.Message)
			}
		})
	}
}
