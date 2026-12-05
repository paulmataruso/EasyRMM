package main

import (
	"path/filepath"
	"runtime"

	"github.com/paulmataruso/easyrmm/agent/host"
)

// repairSharedFolder undoes what builds before the ADR-0084 amendment did to
// /usr/local/bin (mode 0700), once. The log record is shipped to the server.
func (e *env) repairSharedFolder() {
	if runtime.GOOS != "linux" || e.store.Dir() == "" {
		return
	}
	done, err := host.RepairSharedFolder(host.UsrLocalBin, filepath.Join(e.store.Dir(), "usr-local-bin-repaired"))
	if err != nil {
		e.log.Warn("could not check the mode of "+host.UsrLocalBin, "error", err)
	} else if done {
		e.log.Warn(host.UsrLocalBin+" was root-only (mode 0700), left by an earlier agent; it is set back to 0755", "folder", host.UsrLocalBin)
	}
}
