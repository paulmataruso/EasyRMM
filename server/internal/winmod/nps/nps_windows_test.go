//go:build windows

package nps

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// TestScriptsOnWindows runs every NPS script in Windows PowerShell. The runner has no NPS role, so each must say
// module_missing.
func TestScriptsOnWindows(t *testing.T) {
	rolekittest.RoleAbsentPath(t, "NPS", Actions())
}
