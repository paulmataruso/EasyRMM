# ADR-0096: Both agents on every device

* Status: Accepted (2026-12-03). Implemented.
* Asked for by the owner (2026-11-30): installing one agent installs both.
  Every managed computer has the EasyRMM agent and the EasyPatch agent,
  linked to the device.
* Builds on: ADR-0030 (the link), ADR-0031 (the install), ADR-0040
  (automatic installs), ADR-0069 (the one Repair button).

## Context
On the owner's host 4 of 20 devices had no patching link at one point. The
install is two steps in two places: the EasyRMM agent enrolls (Windows
installer, Linux package, install command), and later the server asks that
agent to install the EasyPatch agent (a sweep of automatic installs, every
minute) and the link check (every minute) joins them. Nothing showed a
device that was missing the second step, nothing put it right but a hand
install, and several failures went quiet.

## What the code does today (the ways a device ends up without it)
Found by reading the install and link code:

1. **Automatic installs are off** for the organization (a super administrator
   turned them off, or the link predates ADR-0040). Only a hand install helps.
2. **No inventory yet.** An install needs the device's first inventory, to
   know there is no EasyPatch agent. A device that never reports one waits.
3. **An old EasyRMM agent** that cannot install waits with a note until it
   updates.
4. **No package** for the platform and processor: Windows arm64, 32-bit
   Linux, macOS, or an engine release that lacks one. The install fails with
   a reason on the device, and nothing said it for the whole console.
5. **Failures end for good.** An automatic install is tried three times, an
   hour apart; after that the device stays failed. (Fixed here: the state is
   shown, and Repair starts it again from the start.)
6. **A success that left nothing.** An install reported done stayed "done"
   for good, so an agent removed later, or one that never came up, was never
   installed again. (Fixed here: an hour after a success, a device that still
   reports no agent is queued again, for organizations with automatic
   installs.)
7. **An agent that is there but not linked** (enrolled with another server,
   host name or serial differs, endpoint gone). The install path refuses an
   agent that exists, by design (ADR-0031: no second agent, no move), and the
   link check only says why in Settings.
8. **Patching stopped for the device** (opt-out) or removal in progress: not
   an error, no agent on purpose.
9. **Quick Assist computers** have an ad hoc agent for one session. They are
   single-agent by design (ADR-0080): the Quick Assist runner starts the
   EasyPatch agent as a confined child of the session, with its own
   enrollment token, and removes it at the end. They are left out of the
   check, the sweep and (fixed here) the manual install, which did not refuse
   them.
10. **Swallowed errors.** The sweep and the link check log a failure and
    carry on; the engine being unreachable leaves the old state, so a device
    looks as it did.

The ADR-0092 private installers install a customer's own software from the
catalog. They never install either agent, so there is no both-agents path in
them; they are not judged by the check.

## Decision
* **A check per device**, read from the existing link and install rows, never
  stored: `linked`, `not_linked` (an agent the engine has, not linked, with the
  link check's reason), `installing`, `install_failed` (with the agent's
  reason), `missing` (none, and no install under way) and `not_applicable`
  (no EasyRMM agent, another platform, an organization that is not patched,
  patching stopped, or a Quick Assist computer). One piece of SQL decides it
  (`devices.PatchingAgentJoin`), used by the device list, the device, the
  repair plan and the package warning.
* **The device page** says what is missing and where the install stands, as a
  step. **The device list** has a *Patching agent* column when any device
  lacks its agent, and a *Both agents* filter (`patchingAgent=missing`).
* **Repair** (the one button, ADR-0069) gains a step: where the EasyRMM agent
  runs and the device lacks a linked EasyPatch agent, it queues the install
  (the same path as a hand install: the signed instruction, the one-use
  token), or, where the agent is there but not linked, makes the link due for
  a new check within a minute. The plan says so before it asks, the outcome
  says what the step did or why it could not, and the plan's audit row lists
  it. It needs `patch.manage` at the device. Where the EasyRMM agent is down,
  the plan says the install waits for it. An install already under way is not
  started twice.
* **A console-wide warning** for people who manage patching when the engine
  has no package for a platform and processor that enrolled devices run
  (`GET /api/v1/patching/package-gaps`), with the number of devices and how
  many of them have no agent, and a link to the engine's packages.
* **Not changed**: EasyRMM still never installs over an existing EasyPatch
  agent, never moves an endpoint and never re-enrolls (ADR-0031).

## Consequences
* A device that only fails the second step is no longer invisible, and one
  press of Repair, or the sweep an hour later, starts it again.
* The install step of Repair is queued work, not an `agent_repairs` row: its
  progress is the device's check (waiting, installing, failed with the
  reason, linked), which the device page follows.
* Added 2026-12-03: the package warning tells a `.deb` gap from an `.rpm` gap
  (a Linux device is judged by the format of its package manager, dpkg or
  rpm; an unknown one by either), and a device that stays without a linked
  agent for 4 hours raises the alert `patching_agent_missing` ("EasyPatch agent
  missing"). It belongs to no policy: the patching service notes since when a
  device has lacked its agent (`patching_agent_gaps`), opens the alert past the
  grace, and resolves it when the agent is linked or the device no longer needs
  one. Notification rules match it by the condition of that name.

## Amendment 2026-12-04 (decided in review): enrollment queues the install

A proof on Ubuntu 24.04 found that a device enrolled by `install.sh`, with a
token or by approval, had no EasyPatch agent (`missing`) until Repair was
pressed: the sweep only queues installs for organizations with automatic
installs, which is off by default. `install.ps1` does not install the second
agent either; on Windows the same sweep does it, so Windows had the same gap.

The server now queues the install when it creates the device, for every
platform and both ways in (`agents.queuePatchingAgents`, after a site token
enrolls or an approval is decided). The row is the same as an automatic
install (`automatic`, waiting), whether or not the organization has automatic
installs on; that setting still governs the sweep's retries and the
reinstall of a removed agent. Nothing is queued when the organization has no
patching organization, the platform is not Windows or Linux, the processor has
no package, or the computer is a Quick Assist one; the check shows why.
The device has no inventory when it enrolls, so a waiting install is held
back at the heartbeat until the first inventory exists (the install needs it
to know there is no agent) instead of failing. No install script changes.
