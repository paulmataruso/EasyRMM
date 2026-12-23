package jobs

import (
	"errors"
	"os/exec"
	"strings"
	"syscall"

	"golang.org/x/sys/windows/registry"
)

// setCommandLine makes cmd start with line as its whole command line.
func setCommandLine(cmd *exec.Cmd, line string) {
	if line == "" {
		return
	}
	if cmd.SysProcAttr == nil {
		cmd.SysProcAttr = &syscall.SysProcAttr{}
	}
	cmd.SysProcAttr.CmdLine = line
}

// registryKeyExists says whether a key under HKLM exists, in the 64-bit or
// the 32-bit view.
func registryKeyExists(path string) (bool, error) {
	sub := strings.TrimPrefix(path, `HKLM\`)
	for _, view := range []uint32{registry.WOW64_64KEY, registry.WOW64_32KEY} {
		k, err := registry.OpenKey(registry.LOCAL_MACHINE, sub, registry.QUERY_VALUE|view)
		if err == nil {
			_ = k.Close()
			return true, nil
		}
		if !errors.Is(err, registry.ErrNotExist) {
			return false, err
		}
	}
	return false, nil
}
