//go:build windows

package host

import (
	"cmp"
	"context"
	"encoding/binary"
	"fmt"
	"os"
	"os/exec"
	"path/filepath"
	"strings"
	"syscall"
	"time"
	"unicode/utf16"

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
	f, err := os.CreateTemp(filepath.Dir(s.Binary), "start-task-*.xml")
	if err != nil {
		return fmt.Errorf("writing the task's definition: %w", err)
	}
	defer func() { _ = os.Remove(f.Name()) }()
	// UTF-16 with a byte order mark, as the definition says it is.
	text := utf16.Encode([]rune(def))
	b := make([]byte, 2, 2+2*len(text))
	b[0], b[1] = 0xFF, 0xFE
	for _, u := range text {
		b = binary.LittleEndian.AppendUint16(b, u)
	}
	_, err = f.Write(b)
	if cerr := f.Close(); err == nil {
		err = cerr
	}
	if err != nil {
		return fmt.Errorf("writing the task's definition: %w", err)
	}
	if out, err := schtasks(ctx, sys, "/Create", "/F", "/TN", WatchdogTask(s.Name), "/XML", f.Name()); err != nil {
		return fmt.Errorf("registering the task %q: %w: %s", WatchdogTask(s.Name), err, out)
	}
	return nil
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
