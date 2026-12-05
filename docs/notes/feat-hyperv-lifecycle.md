# feat/hyperv-lifecycle (WP-L, Hyper-V lifecycle)

Branch from `origin/int/hyperv`. No migration, no change to `hvlib/src/lib.txt`, no ADR edit.

## What was built

- `server/internal/winmod/hyperv/lifecycle/`: nine actions, `vm_start`, `vm_save`, `vm_pause`, `vm_resume` (tier 1), `vm_shutdown`, `vm_restart` (tier 2),
  `vm_turn_off`, `vm_reset` (tier 3, `hyperv.operate`), `vm_delete` (tier 3, `hyperv.destroy`, optional `deleteFiles`).
  - Params `vmId` + `vmName` (the typed subject; the script answers `vm_renamed` when the name changed).
  - `Guard` = `hvlib.GuardNotClustered`; `Invalidates` = `vm_list`, `vm_get`, `tasks`; `Wait` 5 min (tier 1 and 2), 2 min (tier 3).
  - No action is `Quick` (they are scripts, not native).
  - State changes use `Msvm_ComputerSystem.RequestStateChange` (2, 3, 6, 9, 11) and wait at most 60 s; a failed VMMS job is read by its numeric state and error code.
  - Shut down and restart check the Shutdown service by GUID (enabled, `PrimaryOperationalStatus` ok) before any call, then `Msvm_ShutdownComponent.InitiateShutdown` / `InitiateReboot`. Nothing escalates to a turn off. Shut down waits up to 120 s; the row says `stopping` if the guest is slow.
  - Delete: must be off (`vm_running`), no replication (`replication_enabled`). With `deleteFiles` it reads every chain and `Get-DiskUse` first, removes the VM, then deletes the VM's own chain files leaf to root, stopping at the first file another VM, checkpoint or unattached child uses. It never deletes ISOs, only `.vhd/.vhdx/.avhd/.avhdx`, and only files that pass `Get-PathReason`. It removes the VM's empty folders. The result lists deleted and kept files (200 rows at most, with `truncated`).
- Console, `web/.../hyperv/lifecycle/`: `menu.ts` (menu by state as data), `LifecycleDialogs.tsx` (tier 1 runs on open, one request per VM, per-VM results for a selection; tier 2/3 typed VM name; delete dialog with the files option and a result list), `actions.tsx`, `refusals.ts`. One spread in `vmRegistry.ts`, one entry in `refusals.ts`. Clustered VMs get no actions; an incomplete VM gets only Delete (once off). Bulk is tier 1 only. Step-up is asked by the API client as for every tier 3 action.
- `scripts/ci/hyperv-standins/cases/lifecycle.ps1`: seven small cases (disabled and unhealthy Shutdown service make no state call, clustered, wildcard ID, start, delete not off, delete keeps shared parent and ISO).
- Coverage floor line for `winmod/hyperv/lifecycle` (85) in `check-coverage.sh`.

## Proven where

- Go unit tests (100% of statements): catalogue table, drops, pins, parameters and confirm text, clustered guard, strict decoding, and source-order checks (service check before the call; plan before `Remove-VM`; no `Stop-VM`/`Restart-VM`; DVD never counts as a user).
- Integration (`-tags integration`, run locally against a throwaway Postgres): tiers, typed VM name, step-up failure leaves no job, Technician turns off but cannot delete, clustered 409 before a job, stale inventory is not a refusal, Waits of 2 and 5 minutes, a change drops `vm_list`/`vm_get`/`tasks` and keeps `inventory`/`status`.
- Web (vitest, 28 tests in the Hyper-V folder pass; `tsc` clean; impeccable detect clean): menu by state, permissions, bulk tier 1 only, dialogs send the right requests and show refusal text.
- Real host (read only): `Msvm_ShutdownComponent` has `InitiateShutdown(Force, Reason)` and `InitiateReboot(Force, Reason)`; the Shutdown service GUID is `9F8233AC-...`; `VMReplicationState` is `Disabled` for a VM without replication; `Msvm_ComputerSystem` of a VM has `Caption = 'Virtual Machine'`.

## Not proven (no PowerShell here, harness not merged)

- The PowerShell has not run anywhere. The AST check, the harness cases and a real run are still to do: Windows CI on this branch, then the proof runner. The cases file assumes a harness interface (`$S.AddVm`, `AddService`, `AddDisk`, `AttachDisk`, `AttachDvd`, call names such as `Msvm_ComputerSystem.RequestStateChange`) written from the plan; WP-CI may need to rename these.
- Both VMs on the test host are off, so `PrimaryOperationalStatus` of a running guest's Shutdown service and a live `InitiateShutdown` were not read.

## Decided in review

- `vm_delete` Drops: only the foundation's `vm_list`, `vm_get`, `tasks` for now. `vhd_list`, `switch_list` and `checkpoint_list` do not exist on `int/hyperv`; the catalogue refuses a name that is not an action. When WP-ST, WP-N and WP-CK land, the integrator adds them to the delete's `Invalidates` (one line in `lifecycle.go`) and `TestDropsVMOnly` then needs the longer list for `vm_delete`.
- A CIM filter must be a literal (AST rule), so the VM's `Msvm_ComputerSystem` and `Msvm_ShutdownComponent` are fetched and picked by ID in `Where-Object`.
- `vm_turn_off` is allowed from running, paused and the critical states; `vm_reset` from running and running_critical; `vm_save` from running and paused; delete only from off.
- A VM that VMMS is busy with (`SecondaryOperationalStatus`) is refused `vm_busy` by every action except turn off and reset, so those can still end a stuck VM.
- `deleteFiles` is off by default in the dialog.

## Corrections for the ADR

- Tier 2 and 3 confirm text is `hyperv.<action>:<vmName>` (the VM's name), as the plan's catalogue says; the foundation's `tools_install` types the computer's name.
