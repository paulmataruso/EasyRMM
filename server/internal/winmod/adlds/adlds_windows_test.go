//go:build windows

package adlds

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// TestScriptsOnWindows runs the read in Windows PowerShell. A runner has no AD LDS role, so it must say module_missing;
// a computer with the role must answer in the result format.
func TestScriptsOnWindows(t *testing.T) {
	for _, a := range Actions() {
		res := rolekittest.Run(t, a, `{}`)
		if !res.OK && (res.Error == nil || res.Error.Code != "module_missing") {
			t.Fatalf("%s: want instances or module_missing, got %+v", a.Name, res.Error)
		}
	}
}
