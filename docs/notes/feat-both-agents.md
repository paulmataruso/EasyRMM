# feat/both-agents

Owner rule (2026-11-30): installing one agent installs both. Design: ADR-0098 (the number is a guess;
renumber at integration if it clashes).

## For the changelog
* A both-agents check per device (linked, not linked, installing, install failed, missing, not applicable),
  on the device page and as a *Patching agent* column and a *Both agents* filter on the Devices list.
* The one Repair button also installs a missing EasyPatch agent, or has its link checked again; the plan and
  the outcome say so.
* A console-wide warning when the patching engine has no agent package for a platform and processor that
  devices run.
* An automatic install that succeeded but left no agent (removed later, or never came up) is queued again an
  hour later. A manual install no longer accepts a Quick Assist computer.

## The ways a device ends up without it (from the code)
1. Automatic installs off for the organization (`easypatch_organizations.auto_install`; default false in
   migration 00014, true for links made by the reconciler and by import).
2. No inventory yet (`ineligible()` and the sweep both need `device_inventory`).
3. EasyRMM agent too old to install (`noteOldAgent`): waits forever, shown only on the install row.
4. No package for the platform or processor (Windows arm64, 32-bit, macOS; or an engine without one): the
   install fails with a reason on the device; nothing console-wide before this slice.
5. An automatic install is tried three times, an hour apart, then stays failed (`autoAttempts`). Now shown
   as "Install failed"; Repair restarts it from attempt 0.
6. A success was final: `SweepInstalls` skips devices with any `easypatch_installs` row, so a removed agent was
   never reinstalled. Fixed (re-queue an hour after a success while the device reports no agent).
7. An agent that exists but is not linked: the install path refuses it by design (ADR-0031); only Settings
   showed it. Now shown; Repair re-checks the link.
8. Opt-out and removal in progress: intentional.
9. Quick Assist computers: single-agent by design (ADR-0080; the runner starts a confined ad hoc EasyPatch
   agent for the session). Excluded from the sweep already; `ineligible()` did not refuse them: fixed.
10. Errors are logged and swallowed in `SweepInstalls`, `SyncLinks` and the heartbeat (`AgentHeartbeat`), by
    design (the heartbeat must count); an unreachable engine leaves the old state.

All enrolment paths (Windows MSI, deb, rpm, install command) end at the same server rule: they enroll an
EasyRMM agent only; the EasyPatch install is queued by the sweep (organization with automatic installs) after
the first inventory. The ADR-0092 private installers deploy customer software and never install either agent;
nothing to change there.

## Proven, and where
* Real PostgreSQL integration tests (`-tags integration`): the check's states for every case, the list filter,
  `EnsureAgent` (install, retry after failure, relink, refusals), the package gaps, the install plan of the
  Windows installer / deb / rpm / install-command paths (instruction packages fit platform and processor),
  the re-queue of a vanished install, Repair's plan and outcome with a missing agent.
* Unit tests: the decision table (`TestDecideInstallsAMissingPatchingAgent`); web tests for the card, Repair,
  list filter and column, and the banner (`bothAgents.test.tsx`).
* Not proven on a real computer: the Win11 test VM's device lives on the owner's host, which this slice may not
  touch, so the check was not looked at on the VM's device. No agent code changed, so nothing new runs on the VM.

## Not done
* An alert (not only a banner and a column) for a device that stays without its agent.
* The package warning does not tell `.deb` from `.rpm` gaps on Linux.
* The install step of Repair is queued work (the device's check follows it), not an `agent_repairs` row with
  steps; the dialog and card show its state, not a live per-step log.
