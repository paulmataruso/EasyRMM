# feat/hyperv-create: WP-C, create virtual machine

Branch from `int/hyperv-w1` (d448f9ac). One action, `hyperv.vm_create`; the New VM wizard; no migration, permission, job kind or ADR number.

## Built

- `server/internal/winmod/hyperv/create/`: the action (tier 1, `hyperv.manage`, timeout 600, wait 5 minutes, `Operation: "create"`, `Reserve`
  for a new fixed disk, `Check` for the bounds, memory rules, disk mode needs, generation 1 and `.vhd` rules), `src/vm_create.body` (checks,
  then `Start-HvOperation`), `src/lib.txt` (the checks and the plan), `src/steps.psm1` (the runner's steps `disk`, `promote`, `vm`,
  `clear_marker`, `start`, their `Test-Step`, three `Undo-`, `Get-Safe-create`).
- Web `hyperv/create/`: `CreateWizard.tsx` (five steps, one request, then Tasks), `createModel.ts` (state, checks, request), `refusals.ts`, `index.ts`
  (toolbar "New VM", `hyperv.manage`), `create.test.tsx`.
- Tests: `create_test.go` (100 percent coverage), `create_windows_test.go`, `scripts/ci/hyperv-standins/cases/create.ps1` (refusals; the whole operation
  through the real runner for a fixed disk, a copy, a dynamic disk and no disk; the rollback functions on what each made),
  `jobs/winmod_hyperv_create_integration_test.go` (who may, audit rows, one record per opId, server-only parameters, checks before a job, reservation by
  drive, wait and drops, not-started settlement).
- Docs: ADR-0099 "WP-C" sub-section, `docs/operations/hyper-v.md` "New VM".

## Departures from the brief

1. Flat parameters in MB and GB (a parameter is a 32-bit number, not an object): `memoryDynamic`, `memoryStartupMB`, `memoryMinMB`, `memoryMaxMB`, `diskSizeGB`.
2. The result carries `opId` and `state`, not `vmId` (the machine does not exist at the answer).
3. Refusal codes: `vhd_busy` instead of `vhd_in_use`, `not_found` (message names the file) instead of `iso_missing` and `parent_missing`, and no `insufficient_memory`
   pre-check, because `server/internal/hyperv/apply.go` settles only the contract's 7.1 codes as not started. Reported to the integrator, who is extending the list; then
   the codes come back.
4. Reserve covers fixed new disks only (the server does not know a copy's size); the script checks a copy's space itself.
5. `Invalidates` omits `vhd_list` and `switch_list` (they do not exist yet).
6. Copy uses `ConvertVirtualHardDisk`, keeping the type (a differencing source becomes dynamic). Unproven until the Windows run shows it.
7. The request audit row lists the parameters the framework lists (including paths); there is no hook to leave paths out.
8. A short window between `New-VM` and the notes marker exists (`New-VM` has no `-Notes`); a machine found there is `exists` on the next try.

## Framework defects reported

- `notStartedCodes` lacks codes the briefs use (above).
- `Reserve` receives `json.Number`, `Check` receives `int64`.
- `Start-HvOperation`: no defect found; the registry path is exercised by `cases/create.ps1` on the Windows runner.

## Unproven (stated honestly)

Server 2016 to 2022, Server Core, clusters, a host with `AllSigned`, a real guest operating system, vTPM on a client SKU, `ConvertVirtualHardDisk` with a differencing source.

## Proof sheet (real machine; the proof runner fills Seen)

| Step | Do | Expected | Seen |
|---|---|---|---|
| P-C1 | Gen 2, dynamic memory, new 8 GB disk, internal switch, VLAN 10, Linux ISO, Secure Boot "UEFI CA", vTPM, start | One operation in Tasks ends Finished; machine running; each setting read back equals what was chosen; no Incomplete mark | |
| P-C2 | Fixed 4 GB disk; then a copy of a template | One operation each in Tasks with progress of the disk step; template file unchanged (size and time); copy has its own file | |
| P-C3 | A missing ISO path; then kill the agent mid-create | Missing ISO: refused (`not_found`, names the ISO), nothing left, no record in Tasks as unknown. Killed: machine shows Incomplete; Resume finishes it; or Delete / Roll back removes it | |
| P-C4 | Create a name that exists | Refused `exists`, nothing made | |
| F7 | Create while the agent restarts | Operation continues in the runner; ends Finished | |
| F8, F8b | Stop the runner mid-step; repair the runner | Step never "done" by a boot; Resume or Roll back as the safe-state text says | |
| F9 | Reset the host mid-create | Entry interrupted after boot, nothing restarted by itself; Resume or Roll back | |
| P-D5 | Fixed disk bigger than free space minus the reserve | `insufficient_space`, nothing written | |
| X10 | Machine policy AllSigned | `runner_unavailable` naming `all_signed`, nothing started | |
| S19 | Folder on a mount point or junction | `path_refused`, first | |
