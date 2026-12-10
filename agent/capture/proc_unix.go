//go:build !windows

package capture

import (
	"os/exec"
	"syscall"
	"time"
)

// setProcessGroup puts the child in a group of its own, so that the agent's
// own signals do not reach it.
func setProcessGroup(cmd *exec.Cmd) {
	cmd.SysProcAttr = &syscall.SysProcAttr{Setpgid: true}
}

// stopProcess asks the child to end (SIGINT, so tcpdump flushes the file) and
// kills it when it has not ended after grace.
func stopProcess(cmd *exec.Cmd, exited <-chan struct{}, grace time.Duration) {
	if cmd.Process == nil {
		return
	}
	_ = cmd.Process.Signal(syscall.SIGINT)
	select {
	case <-exited:
	case <-time.After(grace):
		_ = cmd.Process.Kill()
	}
}
