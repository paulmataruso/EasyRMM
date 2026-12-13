//go:build windows

package transfer

import (
	"strings"
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// TestHyperVToolsOnWindows: on a computer with the tools and a running service every script answers an empty request itself, in the result
// format and with no operation started (invalid_params, not_found or path_refused); without them it says why it cannot.
func TestHyperVToolsOnWindows(t *testing.T) {
	for _, a := range Actions() {
		name := strings.TrimPrefix(a.Name, "hyperv.")
		t.Run(name, func(t *testing.T) {
			res := rolekittest.Run(t, a, `{}`)
			if res.OK {
				t.Fatalf("%s answered an empty request ok: %s", name, res.Data)
			}
			switch res.Error.Code {
			case "invalid_params", "not_found", "path_refused", "module_missing", "hyperv_not_running", "os_unsupported":
			default:
				t.Fatalf("%s answered %s (%s)", name, res.Error.Code, res.Error.Message)
			}
		})
	}
}
