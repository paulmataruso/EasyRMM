# ADR-0136: SYSVOL replication health on a domain controller

* Status: Accepted (2026-12-26); built.
* Builds on: [ADR-0075](0075-active-directory.md) (the Active Directory module).

## Context

Group Policy that does not apply is very often a broken SYSVOL replication.
ADR-0075's health check reads directory replication, which is a different
mechanism, and only whether this controller shares SYSVOL and NETLOGON.

## Decision

A read, `sysvol_health`, and one write, `sysvol_resume`, in the Active
Directory module, shown as *SYSVOL replication* on the Directory view.

### What is read

* The domain's migration state from `msDFSR-Flags` on
  `CN=DFSR-GlobalSettings` (not from `dfsrmig`, whose words are in the
  computer's language). Anything but *eliminated* means the File Replication
  Service (FRS) is still in use, shown in red: current Windows Server no
  longer has it.
* For each controller (at most 30): the two shares, DFS Replication's state of
  `SYSVOL Share` (`root\MicrosoftDFS`), the newest DFS Replication events
  (2212, 2213, 2214, 4012, 4604, 4614, 5002, 5008, 5014) and the backlog each
  way.

### What one controller can see of another

Proven in the test lab: running as SYSTEM, a controller can see another's two
shares over SMB, but its WMI (`Access is denied`) and event log are closed to
the other controller's computer account. Those fields are then empty, the row
says so, and the view asks for the check to be run on each controller. The
backlog needs the partner's WMI, so by default it *cannot be read*. Where an
environment does allow the remote reads, they are filled in. A share is
reported missing only for Windows' "network name cannot be found"; any other
failure is "could not see".

The read does not use the organization's Active Directory account: ADR-0125
uses it for changes, and a scheduled or cached read should not carry a domain
administrator's password.

### Resume

`sysvol_resume` calls `DfsrVolumeConfig.ResumeReplication` for the volume that
holds SYSVOL, the call event 2213 itself gives. It is refused unless, of
events 2212, 2213 and 2214 for that volume, 2213 is the newest. It needs
`ad.manage`, a step-up and the computer's name typed, and is audited.

It repairs the computer it runs on and writes nothing to the directory, so it
is exempt from the chosen-controller rule (ADR-0075 section 3): the paused
controller is rarely the chosen one. It takes no domain credential.

### Not built: authoritative and non-authoritative restore

Forcing SYSVOL to be rebuilt (the D2 and D4 procedures of FRS, now
`msDFSR-Enabled` and `msDFSR-Options`) is not offered. It is a recovery
procedure over several controllers in a strict order, with services stopped in
between; a wrong choice of the authoritative copy overwrites every
controller's Group Policy. The view links to
[Microsoft's article](https://learn.microsoft.com/en-us/troubleshoot/windows-server/group-policy/force-authoritative-non-authoritative-synchronization).

## Consequences

* The full picture of a domain takes one check per controller.
* The success of a resume follows Microsoft's documentation only: proving it
  needs a controller shut down uncleanly with automatic recovery off, which
  was not done. The refusal on a controller that is not paused is proven.
