package lifecycle

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/realtest"
)

// TestRealOutputs: what a real Windows Server 2025 Hyper-V host printed (testdata/real) is still read by the action that
// printed it.
func TestRealOutputs(t *testing.T) {
	realtest.Parse(t, "hyperv", Actions())
}
