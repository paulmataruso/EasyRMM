# feat/hyperv-checkpoints (WP-CK): checkpoints

Branch from `int/hyperv-w1` (d448f9ac). ADR-0099 sub-section "WP-CK: checkpoints"; operator text in `docs/operations/hyper-v.md`, "Checkpoints". No new ADR number, no migration (98300 unused).

## What is built
* `server/internal/winmod/hyperv/checkpoints/`: `checkpoint_list` (read, 1 minute fresh, 500 at most, `now`, the VM's checkpoint type), `checkpoint_create` (tier 1, operate, runner kind `job`, steps `job`, `name`), `checkpoint_rename` (tier 1, operate, by ID), `checkpoint_delete` (tier 3, destroy, kind `job`, `subtree`), `checkpoint_apply` (tier 3, destroy, kind `apply`, `EndsVM`, `saveCurrent` default on). All by VM ID plus checkpoint ID. `src/steps.psm1` holds the steps; `src/lib.txt` the body helpers.
* Web: Checkpoints view (tree, Now, menu per node), `CHECKPOINT_NODE_ACTIONS` (Rename, Go back, Delete, Delete with everything after it; WP-T's Export is appended), "Create checkpoint" in the VM menu, refusal texts.
* Tests: catalogue table, parameter and result tests (Go); PowerShell cases `scripts/ci/hyperv-standins/cases/checkpoints.ps1` (real Hyper-V); integration test `server/internal/jobs/winmod_hyperv_checkpoints_integration_test.go`; vitest `checkpoints/checkpoints.test.tsx`.

## Departures from the brief
1. `checkpoint_create` has a second step `name` (kind `job` otherwise has one). `CreateSnapshot` takes no name.
2. Refusals `checkpoints_disabled`, `checkpoint_renamed`, `replica_checkpoint` are before the journal write but are not in the server's `notStartedCodes` list; the record settles through the journal read. The integrator may add them (`server/internal/hyperv/apply.go`).
3. The subject of apply and delete is the checkpoint's name.
4. `.gitattributes`: one line so `hyperv/**/*.psm1` keeps LF (it is embedded and pinned). Needed by every package that has a steps file.
5. `web/.../access/vmaccess.test.tsx`: its order check took the last six VM menu keys; it now reads the order among its own keys, because every package that adds a VM action broke it.
6. The vm_delete drops (`lifecycle.go`) should add `hyperv.checkpoint_list` when this merges (the integrator, as the lifecycle comment says).
7. The default name has no colon (`EasyRMM 2026-12-12 10-30`): a new name may not hold one.
8. `checkpoint_delete` of a Recovery checkpoint and `checkpoint_apply` to one are allowed with a warning, as briefed.

## Unverified facts (checked against the docs, not on a machine)
* `Msvm_VirtualSystemSnapshotService`: `CreateSnapshot(AffectedSystem, SnapshotSettings, SnapshotType 2)`, `DestroySnapshot(AffectedSnapshot)`, `DestroySnapshotTree(SnapshotSettingData)`, `ApplySnapshot(Snapshot)` match the Microsoft documentation. The Windows runner cases exercise them for real.
* With `SnapshotType` 2 and empty settings, Hyper-V picks Production or Standard from the VM's own setting: to be seen in P-K2.

## Proof sheet (real machine; the proof runner fills Seen)
| Step | Expected | Seen |
|---|---|---|
| P-K1 Create three levels, two with the same name, in one VM | Tree shows three levels, both same-named nodes, Now under the newest | |
| P-K1 Rename the middle one | Only that one is renamed | |
| P-K1 Apply an older one on a running VM with "save current" on | Dialog says it is turned off; a new checkpoint exists; VM is off and at the checkpoint; Now under the target | |
| P-K1 Delete one in the middle | Gone; children stay; Tasks shows the merge; Now unchanged | |
| P-K1 Delete a subtree | Node and all below are gone | |
| P-K2 Record `SnapshotType` of a Production checkpoint of a Windows guest (the list's `type`) | Value written down; WP-H's `hyperv_checkpoint_old` reads it | |
| P-K3 A checkpoint overnight with a 1-day policy (with WP-H) | `hyperv_checkpoint_old` opens | |
| F10 Apply, host restart between steps (best effort) | Operation interrupted; safe-state text says where; Resume finishes; Roll back applies the saved checkpoint, deletes nothing | |
| F12 Cancel on a merge job | `merge_job` refusal | |
| Checkpoints off in the VM's settings, Create | Refusal `checkpoints_disabled` with its sentence | |
| Same opId twice | 409 `operation_exists`, one checkpoint | |
| Technician tries Apply or Delete | 403 | |
| Apply or Delete without a recent step-up | 401 `step_up_required` | |

Not proven: Server 2016 to 2022, Server Core, a cluster, a Replica checkpoint (refused by code only).
