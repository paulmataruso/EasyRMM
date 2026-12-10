# feat/wu-health: Windows Update health, repair, retries, restart (owner item 8, spec WU1 to WU5)

Spec: `research/wu.md` (TacticalRMM versus EasyPatch). No TacticalRMM code was read or copied; everything is written
from Microsoft's documentation of the Windows Update Agent, the Windows Update error codes and the documented reset of
the Windows Update components (stop `wuauserv`, `cryptSvc`, `bits`, rename `SoftwareDistribution` and `catroot2`).

## What is built

| WU | Where |
|---|---|
| WU1 health detection | Agent: `WmiInventoryCollector` reports `WindowsUpdateServices` (cryptsvc, bits, wuauserv, UsoSvc: start mode and state, nulls for a missing one). Shared: `WindowsUpdateHealth` (which HRESULTs and which service states mean broken). Engine: `WindowsUpdateHealthTracker` sets/clears `endpoints.windows_update_health` (+ `_detail`) from inventory, failed scans, failed installs and completed repairs; events `WindowsUpdateBroken` / `WindowsUpdateHealthy`; `windowsUpdateHealth` in the endpoint detail |
| WU2 repair job | Agent: `WindowsUpdateRepairService` (`sc.exe` through the existing `ProcessProgramRunner`; fixed steps; per-step results as diagnostics), `WindowsUpdateRepairHandler`, `JobRunner` wiring, capability `repair-windows-update`. Engine: `JobType.RepairWindowsUpdate`, `POST /endpoints/{id}/repair-windows-update`, capability gate, 30-minute expiry, one at a time, completed repair clears the mark and queues a scan. EasyRMM server: `Service.RepairWindowsUpdate`, `POST /api/v1/patching/devices/{id}/repair-windows-update` (`patch.manage`, audit `patch.repair_windows_update`). Console: device Patches tab banner, toolbar button, dialog with the optional store reset |
| WU3 bounded retry | Policy `maxInstallRetries` (default 2, 0 to 10) end to end (entity, migration, effective policy, DTOs, Go client and validation, policy editor, device policy view). `InstallPreviewService` leaves updates with `FailedAttempts > limit` out of **scheduled** installs (`SkipReasons.RetryLimit`); `UpdateReconciler` resets the count on a new revision. Finding: before this the schedule retried a Failed update at every window with no limit |
| WU4 restart after install | Policy `restartAfterInstall` (default off). `JobService` queues one Restart job (Countdown 15 min, OnlyIfPending, trigger System, "Restart after installing") when a **scheduled** install completes needing a restart |
| WU5 severity presets | Audited, nothing added: categories, the rollout delay, rings through tags, exclusions and holds already cover per-severity approval (see the operations guide) |

## Departures from the spec

* **Broken HRESULT list.** The spec named `0x8024402C`, `0x80240020` and `0x800F0922`. Those are a name that cannot be
  resolved, an update that needs a signed-in user, and a servicing failure; none of them is mended by starting services
  or renaming the stores, and offering a repair for them would mislead. The list is instead the codes Microsoft documents
  for a disabled service (`0x80070422`), BITS (`0x80246008`), the component store (`0x80073712`, `0x800F0831`) and the
  download and data stores (`0x8024200D`, `0x80246007`, `0x8024000E`, `0x8007000D`). `0x80073712`/`0x800F0831` need DISM
  to mend fully; the repair job does not run DISM (the existing detail text for those codes still says so).
* **Retry is by updates over the limit, not a counter in the job.** The policy limit applies where the scheduled job is
  built (the preview's filter), the same mechanism that already leaves out held and offered-again updates.
* **Restart after install is only for scheduled installs**, with a fixed 15 minute countdown and `OnlyIfPending`,
  not a full set of restart options. An administrator's install never restarts.
* **No ADR.** Nothing here changes a decision; it follows ADR-0069's fixed-job pattern. No EasyRMM (Go) migration: the
  server stores nothing new (the engine has the new columns). Engine EF migrations: `20261210120000_WindowsUpdateHealth`,
  `20261210120100_InstallRetriesAndRestart` (hand written like `JobDiagnostics`, snapshot updated). The integrator's
  prefix 99500 is therefore unused.
* The repair completes by queueing a scan; it does not queue an inventory refresh, because the agent has no such job
  (inventory is on its own schedule). The services are re-evaluated at the next inventory.

## What a real-machine proof must show (not done: code and CI only)

On a vCenter Windows VM with the new agent:

1. Disable `wuauserv` (`sc config wuauserv start= disabled`), wait for the next inventory (or restart the agent): the
   device's Patches tab shows *Windows Update is broken* naming `wuauserv`. Event list shows *Windows Update is broken*.
2. **Repair Windows Update** without the reset: the job completes, diagnostics list `[ok] Enable wuauserv` and the starts,
   `wuauserv` is Manual and Running, a scan job follows, and the banner clears at the next inventory.
3. Repeat with the reset ticked, after putting junk in `C:\Windows\SoftwareDistribution\Download`: both folders become
   `*.old-<time>`, Windows recreates them, a second repair keeps only the newer `.old-*`, the following scan succeeds.
4. A repair that cannot succeed (stop `wuauserv` and make it undeletable, or a missing `UsoSvc` is fine) fails the job with the
   failed step shown; the banner stays.
5. Retries: make an update fail three times at scheduled windows (default 2): the third failure's next window leaves it
   out (job item skipped as *RetryLimit*, device still shows it failed); an administrator's *Install updates* still tries it.
6. Restart after installing, on one VM: policy on, a scheduled install that needs a restart queues *Restart after
   installing* with a 15 minute countdown and the computer restarts only if still pending; off, or an install started by hand: no
   restart job.
7. Windows Server without `UsoSvc` (2016) is not reported broken.

Not run locally: anything on Windows (the Windows agent project compiles on Linux with `EnableWindowsTargeting`; the
service and folder code ran only against fakes and temporary folders).
