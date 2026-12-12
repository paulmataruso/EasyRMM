# feat/hyperv-transfer (WP-T): export, import and storage move

Built on `int/hyperv-w1` (merged at 142a1dc7). Five actions, all `hyperv.manage`: `vm_export`, `checkpoint_export` (tier 1, operation `write`),
`import_check` (no confirmation, operation `check`), `vm_import` (tier 2, operation `import`), `vm_move_storage` (tier 2, operation `storage_move`, `EndsVM`).
Package `server/internal/winmod/hyperv/transfer`, web `web/src/pages/devices/modules/hyperv/transfer`, runner proofs `scripts/ci/test-hyperv-transfer.ps1`
(18 cases, all passed on a hosted Windows Server 2025 runner, which has real Hyper-V), integration test `server/internal/jobs/winmod_hyperv_transfer_integration_test.go`.
No migration, no ADR number (ADR-0099 section "WP-T" amended), no job kind.

## How it works
* Export, import and move are started by the runner (`src/steps.psm1`, kinds `write`, `import`, `storage_move`); the scripts only check, journal and arm it.
  The export job (`ExportSystemDefinition`) and the move job (`MigrateVirtualSystemToHost`) are VMMS jobs; the runner reads them by ID. Nothing cancels one.
* `import_check` is inline: the script makes a planned VM, checks it and destroys it, writing its three steps first (the same shape as `vm_delete`).
* `src/lib.txt` and `src/steps.psm1` share one block of planned-VM helpers; `TestSharedBlockIsIdentical` keeps the two copies equal.

## Departures from the brief (each decided on evidence from the runner)
1. **`sizeMb`, not `sizeBytes`**: a numeric parameter is at most 2^31-1.
2. **An exported configuration keeps the old absolute disk paths**, so the brief's "disks the configuration names lie inside the folder" would refuse every import of an export. `check_disks` takes each disk from the folder's copy and repoints the planned VM; the refusals are for a disk with no copy in the folder, another VM's disk, a non-disk file and a physical disk. DVD and floppy images outside the folder are detached.
3. **`import_check` has `Changes: true`** (a framework operation must be a change) and its answer is kept an hour.
4. **Storage move CIM call**: no `DestinationHost` (every value is refused with 32773), the default `Microsoft:Storage` setting, `NewSystemSettingData` and `NewResourceSettingData`.
5. **Staging**: each try writes into `.easyrmm-partial-<opId8>\a<attempt>`, so a Resume never reuses or deletes a partial export (it is a leftover).
6. **New refusal codes** `import_changed` (the folder is not the VM that was checked), `same_folder`. The server's `notStartedCodes` needs `same_folder` (a refusal before the journal write); the integrator adds it.
7. **Steps file is not read by the module's `sources()` test**, so the codes only the runner prints (`import_disk_outside`, `import_incompatible`, `import_changed`) are also in the shared block that `lib.txt` carries.
8. **A step added to `.github/workflows/backend-tests.yml`** runs `test-hyperv-transfer.ps1`.
9. **`vmaccess.test.tsx`**: its last-of-the-registry assertion lists the transfer package's two VM menu lines (`export`, `move_storage`) after the access lines, exactly; the list grows by each package that merges after this one.
10. **`.github/workflows/backend-tests.yml` has one added step** ("Hyper-V transfer proofs", after the runner proofs). It is a shared file: the merge must keep every builder's steps.

## hvlib defect (fixed on int/hyperv-w1 at 0edb5d38, merged: Test-LiveVmFile; the Roll back proof now keeps the source registered)
`Get-FileVerdict` refuses to delete a `.vmcx`, `.vmrs` or `.vmgs` whose file name is a registered VM's (or checkpoint's) ID. The staged files of an export of an
existing VM are named by that ID, so Roll back of an interrupted export and Leftovers delete the staged disks but not those three files while the source is registered.
Suggested fix: skip the by-ID rule for a path with a `.easyrmm-partial-*` segment (the path-based use check still applies). The runner proof "Roll back" removes the source VM first for this reason.

## Proved on the runner (CI, Windows Server 2025)
Export staged and promoted; running VM export keeps running; checkpoint export; import check with source present, switch missing, bad file, two configurations;
import in place keeping the ID with the missing switch mapped (P-T2), left disconnected, wrong name refused; new ID with the source present (P-T3); `import_disk_outside` for a
missing copy and for another VM's disk; running VM storage move with both folders journalled (P-T4); runner killed during an export then Resume; an import check killed after
its planned VM exists (journalled, interrupted, listed by Leftovers, destroyed by ID); Roll back of an export.
Not proved: Server 2016 to 2022, Server Core, clusters, a differencing disk chain in an import, a move of a VM that has checkpoints, shielded VMs.

## Proof sheet for the real-machine runner (Expected; the proof runner fills Seen)
| Id | Step | Expected | Seen |
|---|---|---|---|
| P-T1 | Export a running VM with 2 disks to a second volume | task succeeds; `<folder>\<name>` has `.vmcx`, `.vmrs`, disks; VM never stops; no `.easyrmm-partial-*` left | |
| P-T2 | Delete the source VM and its folder; import its export, keeping the ID; repeat with the switch removed and mapped | registered with the old ID; disks in the export folder; incompatibility (33012) shown before importing; adapter on the chosen switch | |
| P-T3 | Import with a new ID while the source exists | second VM of the same name, new ID, its disks in the export folder, source untouched | |
| P-T4 | Move a running VM to a second volume | VM keeps running; files in the new folder; both folders listed in Leftovers except the one holding the `.vmcx`, `.vmrs`, `.vmgs` | |
| P-D5 | Export with the destination near the reserve; two exports at once to one volume | `insufficient_space` before any record; the second sees the first's reservation | |
| F1-F6, F23 | Restart the agent, block it and reset the host during an export and a move | export: task interrupted, Resume or Roll back; move: VM never half-moved, Resume checks the effect | |
| S19 | Give each of the five actions a folder that is a mount point | each refuses `path_refused` before any space calculation | |
| T-6 | Import a folder whose configuration names a disk outside it | `import_disk_outside`, no planned VM left, nothing registered | |
