//go:build windows

package adfs

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/rolekit/rolekittest"
)

// TestScriptsOnWindows runs every AD FS script in Windows PowerShell. The
// runner has no AD FS, so each must say module_missing.
func TestScriptsOnWindows(t *testing.T) {
	rolekittest.RoleAbsentPath(t, "ADFS", Actions())
}
