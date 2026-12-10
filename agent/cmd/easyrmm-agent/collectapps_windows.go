//go:build windows

package main

import (
	"context"
	"os/exec"
	"path/filepath"
	"strings"
	"sync"
	"time"

	"github.com/paulmataruso/easyrmm/agent/logcollect"
	"github.com/paulmataruso/easyrmm/agent/logconfig"
)

// granted are the folders the collector's service has been given read access
// to since the agent started.
var granted sync.Map

// grantAppLogs lets the collector's service read the folders of the log files
// of the applications found (IIS, HTTP.sys, the DHCP audit log), which only
// SYSTEM and the administrators can read. The grant is read and execute on
// that folder and what is in it, for the service's own SID and nothing else.
func (e *env) grantAppLogs(found logcollect.Apps) {
	sid := logconfig.CollectorSID()
	for _, f := range found.Found {
		a, ok := logcollect.AppFor(f.Source)
		if !ok || !f.Files {
			continue
		}
		for _, p := range a.Files {
			dir := logcollect.AppLogFolder(p)
			if dir == "" {
				continue
			}
			if _, done := granted.LoadOrStore(strings.ToLower(dir), true); done {
				continue
			}
			ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
			out, err := exec.CommandContext(ctx, "icacls", filepath.Clean(dir), "/grant", "*"+sid+":(OI)(CI)RX").CombinedOutput() //nolint:gosec // a folder of the catalog and the collector's own SID
			cancel()
			if err != nil {
				granted.Delete(strings.ToLower(dir))
				e.log.Warn("the log collector could not be given read access to an application's logs", "folder", dir, "error", err, "output", strings.TrimSpace(string(out)))
			}
		}
	}
}
