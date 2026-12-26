package adrms

import (
	"testing"

	"github.com/paulmataruso/easyrmm/server/internal/winmod/realtest"
)

// TestRealOutputs: every output of a real Windows Server 2025 AD RMS server kept in testdata/real is still read by
// the action that printed it.
func TestRealOutputs(t *testing.T) {
	realtest.Parse(t, "ad_rms", Actions())
}
