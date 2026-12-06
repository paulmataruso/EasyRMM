package host

import (
	"bytes"
	"context"
	"encoding/xml"
	"fmt"
	"strconv"
	"time"
)

// Restarting the agent from the console.
//
// An agent cannot restart itself by stopping itself: whatever would start it
// again goes with it. So the service manager is asked to do both, a few
// seconds from now, and the agent goes on until it is stopped. On Linux that
// is a transient systemd timer (systemd-run) that runs systemctl restart; on
// Windows it is a scheduled task of its own, run once on demand as SYSTEM,
// that runs Restart-Service. Neither is a child of the agent, so neither goes
// with it. If the start after the stop times out, the start watchdog of
// ADR-0084 (watchdog.go) starts the service within five minutes.

// RestartDelay is how long the service manager waits before it restarts the
// agent, so that the agent can answer the job that asked for it.
const RestartDelay = 5 * time.Second

// RestartScheduler is a service manager that can restart a service a few
// seconds from now, from outside the service.
type RestartScheduler interface {
	ScheduleRestart(ctx context.Context, s Service) error
}

// RestartTask names the scheduled task that restarts a service, in the
// scheduler's root folder.
func RestartTask(service string) string { return "EasyRMM restart " + service }

// systemdRestart is the systemd-run command line that restarts a unit after
// RestartDelay: a transient timer, which systemd owns, runs systemctl.
func systemdRestart(systemctl, unit string, now time.Time) []string {
	return []string{
		"--quiet", "--no-block", "--collect",
		"--unit=easyrmm-restart-" + strconv.FormatInt(now.Unix(), 10),
		"--timer-property=AccuracySec=1s", "--on-active=" + strconv.Itoa(int(RestartDelay/time.Second)) + "s",
		systemctl, "restart", unit,
	}
}

// restartScript is what the restart task runs: wait, restart the service, then
// delete the task, which is on demand only.
func restartScript(service string) string {
	return fmt.Sprintf("Start-Sleep -Seconds %d; Restart-Service -Name '%s' -Force; Unregister-ScheduledTask -TaskName '%s' -Confirm:$false",
		int(RestartDelay/time.Second), service, RestartTask(service))
}

// restartXML is the restart task's definition, as schtasks /Create /XML reads
// it: no trigger (only /Run starts it), as SYSTEM, on battery too, five
// minutes at most. powershell is the full path of powershell.exe.
func restartXML(powershell, service string) string {
	esc := func(s string) string {
		var b bytes.Buffer
		_ = xml.EscapeText(&b, []byte(s))
		return b.String()
	}
	args := "-NoProfile -NonInteractive -ExecutionPolicy Bypass -Command \"" + restartScript(service) + "\""
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Restarts the %s service once, when the console asks the agent to restart. Removes itself afterwards.</Description>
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
`, esc(service), esc(powershell), esc(args))
}
