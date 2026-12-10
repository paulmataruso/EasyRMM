//go:build windows

package capture

import (
	"os/exec"
	"time"
)

// setProcessGroup does nothing on Windows: pktmon runs in the kernel, and the
// programs the agent starts there end with Kill.
func setProcessGroup(*exec.Cmd) {}

// stopProcess ends the child; Windows has no SIGINT for a service's child.
func stopProcess(cmd *exec.Cmd, exited <-chan struct{}, _ time.Duration) {
	if cmd.Process != nil {
		_ = cmd.Process.Kill()
	}
	<-exited
}
