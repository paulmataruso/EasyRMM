# ADR-0084: Agent Self-Recovery

**Status:** Accepted  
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
