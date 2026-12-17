//go:build windows

package host

import (
	"bytes"
	"context"
	"encoding/xml"
	"fmt"
	"path/filepath"
	"strings"
	"time"

	"golang.org/x/sys/windows"
)

// RunTaskName names the one-shot task RunAsSystem registers.
const RunTaskName = "EasyRMM run once as SYSTEM"

// RunAsSystem runs exe with args once, as SYSTEM, through a one-shot
// scheduled task (as the restart and watchdog tasks are), waits for it to end
// and removes the task. It is for an administrator's process that must do
// what only SYSTEM may (ADR-0116: resetting a locked service's access list).
func RunAsSystem(ctx context.Context, exe string, args ...string) error {
	sys, err := windows.GetSystemDirectory()
	if err != nil {
		return fmt.Errorf("finding the system directory: %w", err)
	}
	def := runOnceXML(exe, args)
	if err := registerTask(ctx, sys, filepath.Dir(exe), RunTaskName, def); err != nil {
		return err
	}
	defer func() { _, _ = schtasks(context.WithoutCancel(ctx), sys, "/Delete", "/F", "/TN", RunTaskName) }()
	if out, err := schtasks(ctx, sys, "/Run", "/TN", RunTaskName); err != nil {
		return fmt.Errorf("running the task %q: %w: %s", RunTaskName, err, out)
	}
	deadline := time.Now().Add(90 * time.Second)
	for time.Now().Before(deadline) {
		select {
		case <-ctx.Done():
			return ctx.Err()
		case <-time.After(time.Second):
		}
		out, err := schtasks(ctx, sys, "/Query", "/TN", RunTaskName, "/FO", "CSV", "/NH")
		if err != nil {
			return fmt.Errorf("asking for the task: %w: %s", err, out)
		}
		if !strings.Contains(out, "Running") {
			return nil
		}
	}
	return fmt.Errorf("the task %q did not finish in time", RunTaskName)
}

// runOnceXML is the task's definition: on demand only, as SYSTEM.
func runOnceXML(exe string, args []string) string {
	esc := func(s string) string {
		var b bytes.Buffer
		_ = xml.EscapeText(&b, []byte(s))
		return b.String()
	}
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Runs one EasyRMM agent command once, as SYSTEM. Removes itself afterwards.</Description>
  </RegistrationInfo>
  <Principals>
    <Principal id="Author">
      <UserId>S-1-5-18</UserId>
      <RunLevel>HighestAvailable</RunLevel>
    </Principal>
  </Principals>
  <Settings>
    <MultipleInstancesPolicy>IgnoreNew</MultipleInstancesPolicy>
    <DisallowStartIfOnBatteries>false</DisallowStartIfOnBatteries>
    <StopIfGoingOnBatteries>false</StopIfGoingOnBatteries>
    <AllowHardTerminate>true</AllowHardTerminate>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <ExecutionTimeLimit>PT5M</ExecutionTimeLimit>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>%s</Command>
      <Arguments>%s</Arguments>
    </Exec>
  </Actions>
</Task>
`, esc(exe), esc(strings.Join(args, " ")))
}
