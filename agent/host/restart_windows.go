//go:build windows

package host

import (
	"context"
	"encoding/binary"
	"fmt"
	"os"
	"path/filepath"
	"unicode/utf16"

	"golang.org/x/sys/windows"
)

// ScheduleRestart registers the restart task for s and runs it: the task, a
// process of the Task Scheduler's and not of the agent's, waits RestartDelay,
// restarts the service and removes itself. The definition is written beside
// the service's program, where only administrators and SYSTEM may write, for
// as long as schtasks reads it.
func (WindowsServices) ScheduleRestart(ctx context.Context, s Service) error {
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return fmt.Errorf("finding the system directory: %w", err)
	}
	ps := filepath.Join(sys, "WindowsPowerShell", "v1.0", "powershell.exe")
	if err := registerTask(ctx, sys, filepath.Dir(s.Binary), RestartTask(s.Name), restartXML(ps, s.Name)); err != nil {
		return err
	}
	if out, err := schtasks(ctx, sys, "/Run", "/TN", RestartTask(s.Name)); err != nil {
		return fmt.Errorf("running the task %q: %w: %s", RestartTask(s.Name), err, out)
	}
	return nil
}

// registerTask registers a scheduled task from its definition, replacing one
// of the name. The definition is written in dir for as long as schtasks reads
// it, in UTF-16 with a byte order mark, as it says it is.
func registerTask(ctx context.Context, sys, dir, name, def string) error {
	f, err := os.CreateTemp(dir, "task-*.xml")
	if err != nil {
		return fmt.Errorf("writing the task's definition: %w", err)
	}
	defer func() { _ = os.Remove(f.Name()) }()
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
	if out, err := schtasks(ctx, sys, "/Create", "/F", "/TN", name, "/XML", f.Name()); err != nil {
		return fmt.Errorf("registering the task %q: %w: %s", name, err, out)
	}
	return nil
}

// WindowsServices restarts a service through the Task Scheduler.
var _ RestartScheduler = WindowsServices{}
