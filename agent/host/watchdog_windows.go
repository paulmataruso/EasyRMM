//go:build windows

package host

import (
	"cmp"
	"context"
	"fmt"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"

	"golang.org/x/sys/windows"
)

// KeepStarted registers the scheduled task that starts s when it is found
// stopped (see watchdog.go), replacing one that is there. The definition is
// written beside the service's program, where only administrators and
// SYSTEM may write, for as long as schtasks reads it.
func (WindowsServices) KeepStarted(ctx context.Context, s Service) error {
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return fmt.Errorf("finding the system directory: %w", err)
	}
	def := watchdogXML(filepath.Join(sys, "sc.exe"), s.Name, cmp.Or(s.DisplayName, s.Name))
	return registerTask(ctx, sys, filepath.Dir(s.Binary), WatchdogTask(s.Name), def)
}

// stopKeeping removes the task for a service; one that is not there is what
// is wanted.
func stopKeeping(ctx context.Context, service string) error {
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return fmt.Errorf("finding the system directory: %w", err)
	}
	if _, err := schtasks(ctx, sys, "/Query", "/TN", WatchdogTask(service)); err != nil {
		return nil //nolint:nilerr // the query fails for a task that is not there, and there is nothing to remove then
	}
	if out, err := schtasks(ctx, sys, "/Delete", "/F", "/TN", WatchdogTask(service)); err != nil {
		return fmt.Errorf("removing the task %q: %w: %s", WatchdogTask(service), err, out)
	}
	return nil
}

// schtasks runs the system's schtasks.exe and returns what it printed.
func schtasks(ctx context.Context, sys string, args ...string) (string, error) {
	ctx, cancel := context.WithTimeout(ctx, 2*time.Minute)
	defer cancel()
	cmd := exec.CommandContext(ctx, filepath.Join(sys, "schtasks.exe"), args...) //nolint:gosec // the system's own program, fixed arguments
	cmd.SysProcAttr = &syscall.SysProcAttr{HideWindow: true}
	out, err := cmd.CombinedOutput()
	return strings.TrimSpace(string(out)), err
}
