# ADR-0084: Agent Self-Recovery

**Status:** Accepted; implemented (checked 2026-12-03)  
**Date:** 2026-11-27

## Context

A dirty shutdown or Defender quarantine can leave the agent's binary missing
while the enrollment and recovery copy remain intact. The Windows Service
Control Manager (SCM) restarts the service, but the restart fails because
the binary it points at is gone. With only `ServiceRestart` configured, all
three failure actions fail the same way and the agent stays down.

A second failure mode: `CheckAbove` walks every folder from the agent's
directory up to the drive root (C:\). On real-world Windows machines, C:\
often has non-standard ACLs (Everyone:FullControl from an old setup, or
permissions broken by a failed Set-Acl), so the check fails and Defender
exclusions and PowerShell verification are rejected.

## Decision

### 1. SCM recovery command

The first two service failure actions use `RunCommand` instead of
`ServiceRestart`. The SCM runs the recovery copy's `repair-install`:

    "C:\ProgramData\EasyRMM\Agent\recovery\easyrmm-agent.exe" repair-install

`repair-install` copies the binary back, protects its directory, registers
the service and starts it. The third failure action remains `ServiceRestart`
as a fallback: if the recovery copy itself is damaged, a simple restart is
the only thing left to try.

### 2. CheckAbove stops at well-known system roots

`CheckAbove` stops walking after checking a well-known Windows system
directory: `%ProgramData%`, `%ProgramFiles%`, `%ProgramFiles(x86)%` or
`%SystemRoot%`. It does not walk further up to the drive root.

These directories are managed by the OS with well-known default ACLs. The
agent already protects its own directories with explicit ACLs
(`protectedDACL`). Walking above the system roots adds no practical
security: if someone can modify C:\ itself, the entire machine is
compromised.

### 3. Install directory protection

`putService` now calls `Protect` on the install directory
(`C:\Program Files\EasyRMM\Agent`) after copying the binary, ensuring the
directory and its contents are locked to SYSTEM and Administrators
regardless of the installing user or inherited ACLs.

## Consequences

- An agent whose binary is missing recovers automatically through the SCM
  recovery command, with no manual intervention.
- Defender exclusions and PowerShell verification work on machines with
  non-standard drive-root permissions.
- The recovery copy at `C:\ProgramData\EasyRMM\Agent\recovery\` is the
  critical fallback; `KeepRecovery` already maintains it on every startup.
- Existing agents pick up the new SCM recovery actions on the next service
  update (re-install or `repair-install`).

## Amended 2026-11-30: the repair leaves an update's new build in place

Found on real computers when 1.0.0-rc.5 rolled out: an update puts the new
build in place and ends the service with an error code, which is how a
Windows service gets itself started again (ADR-0027). The SCM counts that
exit as a failure like any other, so on the first two failures within the
24-hour reset period it ran the recovery command, and `repair-install`
copied the recovery copy, the previous build, over the new one. The agent
then reported "The update did not take effect: the previous build started
again." An update only took effect when its exit happened to be the
service's third failure of the day, which the server's third attempt, an
hour and a quarter later, made it.

`repair-install` now asks the update's marker first (`update.KeepNewBuild`):

- When the program in place is the build an unconfirmed update put there and
  no repair has left it there before, the repair leaves it, registers the
  service and starts it. The new build is then on probation as after any
  update (ADR-0027).
- When a repair runs again for the same unconfirmed update, the new build
  stopped before it reached the server. The repair puts the recovery copy
  back as before, and the marker tells the previous build why, which it
  reports.
- Without a marker, with one of an update that was undone, or with any other
  program in place, the repair is as it was.

The repair that runs is the recovery copy's, the build being updated *from*.
An agent that has this change keeps a recovery copy with it once it is
confirmed, so updates from it take effect at the first attempt. The update
*to* the first build with this change is still repaired away by the older
recovery copy, up to twice per computer.

`TestUpdateTakesEffectAtOnce` updates between two builds of this code under
the real SCM in CI. The earlier update test starts from a build that
predates this ADR, with `ServiceRestart` as every failure action, which is
why it did not see this.

## Amended 2026-12-02: a scheduled task starts the service when a start did not complete

**What was seen.** One Windows 10 computer in the field did not get its
agent back after an update. With 1.0.0-rc.9 and again with 1.0.0-rc.11 the
service was down for 36 and 35 minutes, until the server's repair reached it
through the EasyPatch agent (ADR-0069). Every other computer was back in
about ten seconds. Its System event log, read through the console:

| Time (UTC) | Event | What it says |
|---|---|---|
| 02:15:21 | 7024 | The EasyRMM Agent service terminated with a service-specific error (the update's exit, as designed) |
| 02:15:21 | 7031 | "It has done this 7 time(s). The following corrective action will be taken in 10000 milliseconds: Restart the service." |
| 02:20:11 | 7009, 7000 | "A timeout was reached (30000 milliseconds) while waiting for the EasyRMM Agent service to connect." The service failed to start |
| 02:25 to 02:31 | 7009, 7000 | The same for Windows' own Diagnostic System Host, Group Policy Client, Windows Installer and AppX Deployment services |

So Windows did restart the service, as a plain restart. The new process did
not reach the service manager within the 30 seconds Windows allows, because
the whole computer was stalled for a quarter of an hour: its own services
could not start either, and the EasyPatch agent's update, which runs at the
same moment after a server upgrade, failed there with msiexec 1601 ("the
Windows Installer service could not be accessed"). A third-party antivirus
is active on that computer; the log shows the stall, not its cause. The two
earlier updates took 3 minutes there and succeeded.

**Why nothing started it again.** Failure actions are for a service that
fails while it runs. A start that does not complete is not such a failure:
Windows logs 7000 and leaves the service stopped. Nothing in this ADR, and
nothing in Windows, tries again.

Two things this showed about what was written above:

- The failure count is not set back when the agent sets its failure actions
  again. It is set back after 24 hours without a failure, so with updates
  closer together than that it keeps growing (7 here), and from the third
  failure on the action is the plain restart, not the recovery command.
- Making the first action a plain restart, which was considered before the
  log was read, would have changed nothing: it already was one.

**Decision.** A scheduled task, `EasyRMM start EasyRMMAgent`, starts the
service when it finds it stopped (`agent/host/watchdog.go`):

- It runs `%SystemRoot%\System32\sc.exe start EasyRMMAgent` as SYSTEM every
  5 minutes, and 3 minutes after the computer starts (a slow start-up is the
  other time an automatic start times out). It runs on battery too, and
  never twice at once.
- It runs nothing of the agent's, so it works whatever state the agent's
  files are in, and there is nothing in it to replace or to trick.
- Starting a service that runs changes nothing: `sc.exe` ends with 1056.
- A service that is **disabled** is not started. That is how to keep the
  agent stopped on purpose; a service that is only stopped is started again
  within 5 minutes.
- It is registered by `install` and `repair-install`, and by the service
  each time it starts, so that an agent that was updated to this build has
  it and one whose task was deleted gets it back. Not being able to register
  it is logged and stops nothing.
- It is removed with the service, before it, by every path that removes the
  service (`uninstall`, a removal the server asked for, a failed install
  that is undone).

Considered and not done:

- *Running the new build once before the restart*, so that an antivirus has
  seen it. The update already does (`version`, ADR-0027), and on this
  computer that run took under two seconds, moments before the start that
  timed out.
- *A second service that watches the first*, or a launcher service that
  never changes. More to install, protect and update than a task that runs
  a program of Windows' own.
- *Raising Windows' limit* (`ServicesPipeTimeout`). It is the computer's
  setting for every service, not the agent's to change.
- *Not updating both agents at the same moment.* It would make the stall
  less likely on a slow computer. Not done here; the retry is needed either
  way.

**What it does not do.** The task does not shorten the stall: on the
computer above the service would have been back when the stall ended, at
about 20 minutes, not after 35. And the update *to* the first build with
the task is still restarted without it, since the task is registered by the
new build when it starts.

**Tests.** `TestTheWatchdogStartsAStoppedService` runs in CI under the real
service manager and scheduler: the installed agent has the task, the task
starts the stopped service and the agent heartbeats as the same device, a
task deleted by hand comes back at the service's next start, and uninstall
removes it. The task's definition was also tried by hand on a Windows 11
computer: it started a stopped service on demand and by its own schedule,
160 seconds after the service was stopped. It has not run on the computer
that showed the fault.

## Amendment 2026-12-05: never change a folder the agent does not own (decided in review)

Section 3 called `Protect` on the install directory. On Linux that directory
is `/usr/local/bin`, shared with every other program, and the agent set it to
mode 0700 on every install and upgrade. Other tools and the log collector's
unit (DynamicUser, exit 203/EXEC) could not run from it.

- The agent never changes the mode of a folder it does not own alone. `Protect`
  on Linux and macOS refuses `/`, `/bin`, `/sbin`, `/usr/bin`, `/usr/sbin`,
  `/usr/local/bin`, `/usr/local/sbin` and `/opt`, and `putProgram` skips it for
  them. A test fails if this comes back.
- Repair: when the agent starts on Linux and `/usr/local/bin` is root-owned
  with mode exactly 0700, it sets 0755 and logs a warning (shipped to the
  server with the agent's logs). It writes the marker `usr-local-bin-repaired`
  in the state folder after its first check, so it runs once and never
  overrides a mode an administrator sets later.
