# Windows Update health, repair and retries

Three things around the patching engine (EasyPatch) that make Windows Update on a computer easier to keep working.
They need the Windows EasyPatch agent that declares the `repair-windows-update` capability (the first part also
needs it for the service report); older agents keep working and simply do not offer them.

## Windows Update is broken

EasyPatch marks a Windows device **broken** when one of two things is true:

| Cause | How it is known | It clears when |
|---|---|---|
| `services` | The agent's inventory reports `wuauserv`, `bits` or `cryptsvc` as disabled or missing, or `UsoSvc` (the Update Orchestrator) as disabled. `UsoSvc` missing is normal on older Windows Server and is not a fault. | The next inventory shows the services fine, or a repair completes |
| `error` | A scan or an install failed with an HRESULT that names a broken component: `0x80070422` (a required service is disabled), `0x80246008` (BITS), `0x80073712` and `0x800F0831` (component store), `0x8024200D` and `0x80246007` (the download store), `0x8024000E` and `0x8007000D` (the data store) | A scan succeeds, or a repair completes |

A name that cannot be resolved (`0x8024402C`), a server that is down or a policy that blocks Windows Update is
**not** broken: repairing the computer would change nothing, and the device keeps showing that error as before.

The device's **Patches** tab then shows a banner with what is wrong and a **Repair Windows Update…** button. The same
button is always in the tab's toolbar for a device whose agent can repair. The engine records a *Windows Update is
broken* event when the mark is set and *Windows Update no longer shows a broken component* when it clears.

## Repair Windows Update

A fixed-step job. The agent runs these steps, in this order, and nothing a job says is ever run as a command:

1. For each of `cryptsvc`, `bits`, `wuauserv`, `UsoSvc`: if the service exists and is **Disabled**, set it to **Manual**
   (`sc.exe config <service> start= demand`). A missing `UsoSvc` is skipped; a missing `cryptsvc`, `bits` or
   `wuauserv` fails the repair.
2. Only when **Also reset the update download store** is ticked: stop the services (`UsoSvc`, `wuauserv`, `bits`,
   `cryptsvc`), then rename `C:\Windows\SoftwareDistribution` and `C:\Windows\System32\catroot2` to
   `<name>.old-<yyyyMMddHHmmss>` so Windows builds them again (Microsoft's documented reset). One older copy of each
   is kept for diagnosis; earlier ones are deleted. Downloaded updates are downloaded again and the update history
   Windows Update shows starts over; installed updates are untouched.
3. Start `cryptsvc`, `bits`, `wuauserv`, `UsoSvc` and wait up to 45 seconds for each to run. `UsoSvc` is best effort.

It installs no update, removes none and **never restarts the computer**. The job's result lists every step as
`[ok]`, `[failed]` or `[skipped]` in its diagnostics (kept 14 days, like other diagnostics), and the job fails when a
required step failed. When it completes, the engine clears the mark and queues a scan; the next inventory reports the
services again, so a repair that did not hold shows the device broken again.

| Action | Permission |
|---|---|
| Repair Windows Update | `patch.manage` on the device (EasyPatch operator role in the engine) |

The action is recorded in the audit log as *patch.repair_windows_update* with the job and whether the store was reset.
A second repair while one waits is refused. An agent without the capability, or a Linux or macOS device, is refused
with the reason.

## Retries of a failed update

Policy value **Retries of a failed update** (default **2**, 0 to 10). Automatic installs (the maintenance window)
try an update that failed this many more times; an update that has failed more often is left out of the scheduled job
(skip reason `RetryLimit`) and stays **Failed** for someone to install. It does not hide the failure: the device still
shows it and the `InstallFailed` alert still fires.

* Counted per update; a new **revision** of the update starts the count again.
* A success clears the count. An administrator's install, or an install of chosen updates, still installs it.
* Set at the default policy, an organization, a site, a tag or a device, like the other policy values.

Before this the schedule tried a failed update at every window without limit.

## Restart after installing

Policy value **Restart after installing** (default **off**). When an **automatic** install (the maintenance window)
completes and Windows needs a restart, the engine queues one restart job: a **15 minute countdown**, and only if a
restart is still pending when it runs. It shows as requested by *Restart after installing*. Installs an administrator
starts never restart the computer on their own, and a failed install queues nothing.

This is separate from EasyRMM's own per-install *restart after* choice (ADR-0030), which belongs to installs started
from the console, and from the recurring restart schedule.

## Severity auto-approve presets

Not added. TacticalRMM approves updates by severity; EasyPatch's policy already does the equivalent with
**Categories** (security, critical, cumulative, …), the **rollout delay** for security and other updates, rings
through tags, and per-update exclusions and holds, so a severity preset would duplicate them.
