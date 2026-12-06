package firewall

import (
	"os/exec"
	"testing"
)

// The generated scripts and pins are what src/ builds (ADR-0089, FW0).
func TestGenCheck(t *testing.T) {
	if _, err := exec.LookPath("bash"); err != nil {
		t.Skip("no bash")
	}
	if _, err := exec.LookPath("python3"); err != nil {
		t.Skip("no python3")
	}
	out, err := exec.Command("bash", "./gen.sh", "--check").CombinedOutput() //nolint:gosec // G204: this folder's own script
	if err != nil {
		t.Fatalf("gen.sh --check: %v\n%s", err, out)
	}
}
