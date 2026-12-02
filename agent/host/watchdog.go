package host

import (
	"bytes"
	"encoding/xml"
	"fmt"
	"time"
)

// The start watchdog (ADR-0084, amended 2026-12-02).
//
// Windows carries out a service's failure actions when a running service
// fails. It never tries again when a start does not complete: a service
// whose process does not reach the service manager within 30 seconds (event
// 7009, then 7000) stays stopped, with nothing left to start it. That
// happens on a computer that is stalled while the start is tried, for
// example by an antivirus or an installer at work, and it happened after
// agent updates, whose restart is such a start: the agent was down until
// the server's repair reached it through the EasyPatch agent, half an hour
// later.
//
// So a scheduled task starts the agent's service when it finds it stopped.
// It runs the system's own sc.exe as SYSTEM, and nothing of the agent's, so
// it works whatever state the agent's files are in. Starting a service that
// runs changes nothing (sc.exe exits with 1056). A service that is disabled
// is not started: that is how to keep the agent stopped on purpose. systemd
// needs none of this: Restart= covers a start that failed.

// WatchdogEvery is how often the task looks.
const WatchdogEvery = 5 * time.Minute

// WatchdogTask names the scheduled task that starts a service when it is
// stopped. It is in the scheduler's root folder, so that removing it leaves
// no folder behind.
func WatchdogTask(service string) string { return "EasyRMM start " + service }

// watchdogXML is the task's definition, as schtasks /Create /XML reads it:
// every WatchdogEvery, and three minutes after the computer starts (a slow
// start-up is when an automatic start times out), as SYSTEM, on battery
// too, never two at once. sc is the full path of sc.exe.
func watchdogXML(sc, service, display string) string {
	esc := func(s string) string {
		var b bytes.Buffer
		_ = xml.EscapeText(&b, []byte(s))
		return b.String()
	}
	return fmt.Sprintf(`<?xml version="1.0" encoding="UTF-16"?>
<Task version="1.2" xmlns="http://schemas.microsoft.com/windows/2004/02/mit/task">
  <RegistrationInfo>
    <Description>Starts the %s service when it is stopped. Windows does not try again when the start of a service times out. To keep the service stopped, disable it.</Description>
  </RegistrationInfo>
  <Triggers>
    <TimeTrigger>
      <StartBoundary>2026-01-01T00:00:00</StartBoundary>
      <Enabled>true</Enabled>
      <Repetition>
        <Interval>PT%dM</Interval>
        <StopAtDurationEnd>false</StopAtDurationEnd>
      </Repetition>
    </TimeTrigger>
    <BootTrigger>
      <Enabled>true</Enabled>
      <Delay>PT3M</Delay>
    </BootTrigger>
  </Triggers>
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
    <StartWhenAvailable>true</StartWhenAvailable>
    <AllowStartOnDemand>true</AllowStartOnDemand>
    <Enabled>true</Enabled>
    <Hidden>true</Hidden>
    <ExecutionTimeLimit>PT5M</ExecutionTimeLimit>
  </Settings>
  <Actions Context="Author">
    <Exec>
      <Command>%s</Command>
      <Arguments>start %s</Arguments>
    </Exec>
  </Actions>
</Task>
`, esc(display), int(WatchdogEvery/time.Minute), esc(sc), esc(service))
}
