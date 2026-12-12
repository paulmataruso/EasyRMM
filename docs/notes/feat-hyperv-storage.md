# feat/hyperv-storage (WP-ST): virtual disks and a VM's drives

Branch `feat/hyperv-storage` from `int/hyperv-w1` (d448f9ac). Migration prefix 98400: **not used** (no migration needed). ADR: no new number; the
"WP-ST" paragraph of ADR-0099's "Amended 2026-12-13" section says what differs from the draft.

## What is built

13 actions in `server/internal/winmod/hyperv/storage`: `vhd_list`, `vhd_get` (reads), `vhd_create`, `vhd_copy`, `vhd_convert` (operation kind `write`:
VMMS storage job into `<folder>\.easyrmm-partial-<opId8>\`, then a promote step), `vhd_compact`, `vhd_expand`, `vhd_shrink`, `vhd_merge` (kind `job`:
one VMMS storage job in place, started by the runner, never cancelled), `vhd_delete` (inline, through `Remove-FileSafely` only, `Registered`),
`vm_disk_attach`, `vm_disk_detach`, `vm_dvd_set`. The steps are in `src/steps.psm1`; helpers in `src/lib.txt`. Web: the Disks section, the Hard drives
and DVD drives cards (`storage/cards.ts`), `diskActions()` (one list for the section's menu and the VM card), dialogs, `refusals.ts`.
PowerShell cases: `scripts/ci/hyperv-standins/cases/storage.ps1` (real Hyper-V; the operations run through the real SYSTEM runner, Windows PowerShell only).

## Departures

* Sizes are whole mebibytes (`sizeMiB`): the framework's integers stop at 2^31.
* `vhd_copy` and `vhd_convert` take a required `sizeMiB`: the most the new file can need as the console read it (copy: the source file; convert to fixed: the whole size; to dynamic: the file). The server reserves it on the target volume; the script refuses `size_changed` if the disk now needs more.
* `.gitattributes`: none from this branch. The integrator adds the LF rule for `*/src/steps.psm1` in the P0 fix (the steps file is SHA-pinned and `*.psm1` is CRLF).
* New refusal codes: `file_type`, `vhd_busy`, `vhd_in_use`, `vhd_is_parent`, `checkpoint_chain`, `parent_missing`, `vhd_differencing`, `not_dynamic`,
  `not_differencing`, `not_larger`, `not_smaller`, `below_minimum`, `no_free_slot`, `boot_disk`, `iso_missing`.
* hvlib defect reported (not patched): P0's Get-ReservedBytes and Start-HvOperation read $p, which taints shared-lib locals and fails the Windows AST step for every package; the integrator fixes it on int/hyperv-w1.
* Not proven: Windows Server 2016 to 2022, Server Core, clusters (refused by the cluster guard and the script).

## Proof sheet (the proof runner fills Seen)

| # | Steps | Expected | Seen |
|---|---|---|---|
| P-D1 | Create a dynamic and a fixed .vhdx; attach the dynamic one to a running VM on SCSI and make it larger; shrink an unattached .vhdx; compact both modes; convert dynamic to fixed; create a differencing disk and merge it; delete an unattached disk | Each ends `succeeded` in Tasks; sizes and types as asked; the staged file is gone; the deleted file is gone | |
| P-D2 | A parent in another folder used by an off VM's differencing disk: delete and merge the parent | Both refused `vhd_is_parent`; file kept | |
| P-D3 | Delete an attached disk; delete an ISO inserted in a DVD drive | `vhd_in_use`; files kept | |
| P-D4 | Delete `hv-guest-1` with its files | A parent another VM uses, and every ISO, are kept | |
| P-D5 | Create a fixed disk that leaves the volume under its reserve | `insufficient_space`; nothing written; no staging folder | |
| S18/S19 | Give each disk action a path in a mount-point folder and in a `.easyrmm-partial-*` folder | `path_refused` for each | |
| F12 | Cancel a disk job from Tasks | Create, copy, convert, compact, expand, shrink can be cancelled by `job_cancel` only; a merge is refused (`merge_job`); no step cancels a job by itself | |
| P-D6 | Detach the boot disk; detach an IDE disk of a running generation 1 VM | `boot_disk`; `vm_must_be_off` | |
| P-D7 | Put an image in a VM's DVD drive and eject it, on generation 1 (off) and generation 2 (running) | Done; the VM row shows it; the file is untouched | |
