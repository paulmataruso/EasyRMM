//go:build !windows

package jobs

import (
	"errors"
	"os/exec"
)

// setCommandLine is Windows only: elsewhere a program gets its arguments as
// a list.
func setCommandLine(*exec.Cmd, string) {}

func registryKeyExists(string) (bool, error) {
	return false, errors.New("this computer has no registry")
}
