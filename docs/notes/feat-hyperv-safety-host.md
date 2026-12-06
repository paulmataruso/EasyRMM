# feat/hyperv-safety-host (W1-S-host): runner, journal, operations actions

Branch from `int/hyperv` e974d16e. Contract: `docs/notes/hyperv-safety-contract.md` (not edited).

## What was built

* **hvlib** (`hvlib/src/lib.txt`, re-pinned in `core`, `lifecycle`, `ops`):
  * journal in the registry (`New-OpJournal`, `Set-OpStep`, `Add-OpOutput`, `Save-OpEntry`, `Write-OpEntry`, `Lock-OpJournal`), one JSON
    `entry` value per key, every write under the journal mutex and flushed, with `revision` and `bootTime`;
  * host hold (`Write-HostHold`, `Test-HostHold`, `Test-HoldLive`, `Get-HostHolds`), `Test-RestartPending` (event 1074);
  * `Get-JobRows`, `ConvertTo-JobState` (moved from core, now through `CIM_ConcreteJob`) and `Get-JobById`, `Read-JobInfo`;
  * `Get-VmFileUse`, `Get-FileVerdict`, `Remove-FileSafely`, `Remove-OwnFile`, `Remove-FolderIfEmpty`, `Get-PathReason` (staging and link
    refusals), `Test-ReparseUnder`, `Get-SmbBlock`;
  * runner files and task: `Install-OpRunner`, `Start-OpRunner`, `Wait-OpAck`, `Start-OpWithRunner`, `Get-OpRunnerState`, `Get-VolumeSpace`
    (a seam so the reserve case is deterministic; see "Self-test finding").
* **core**: `tasks` rows carry `instanceId` (case kept), and `opId`/`step` when a journal entry names the job.
* **lifecycle**: `vm_delete` writes its plan to the journal first (inline entry, no runner), deletes only through `Remove-FileSafely`,
  refuses without `_registeredVmIds` when `deleteFiles` is on, takes an optional `opId`.
* **ops** (`server/internal/winmod/hyperv/ops/`): nine actions; `runner/_hvrun.ps1` (loop, boot rule, service wait, work tasks, pruning,
  tombstones, self-clean); `testdata/steps-test.txt`.
* **gen.sh**: a body whose first line is `# @runner` gets the runner text (hvlib + `_hvrun.ps1`), its SHA-256 and the package's
  `src/steps.psm1` as constants. The runner's task command checks owner, DACL and SHA-256, then runs the bytes it read.
* **Host holds**: `jobs/maintenance/windows.ps1` and the four library scripts exit 3 under a live hold.
* **EasyPatch**: `RestartHandler` defers while a hold is live (host clock), still fails at `MaxWait`; capability `hyperv-hold` is in
  `AgentCapabilities.All` (the engine drops any capability not in `All`, so the list had to change); `WindowsHyperVHold` reads the registry.
* **Agent uninstall** (`agent/cmd/easyrmm-agent/removal_hyperv*.go`): runner, task, journal and holds stay while an entry is open.
* **CI**: `check-winmod-ast.ps1` rule `background`; `cases/ops.ps1`; `scripts/ci/test-hyperv-runner.ps1` and its workflow step; Go lints
  (only three helpers delete, one job class, no background jobs); coverage floor for `ops`.

## Proofs

Windows CI results (hosted `windows-latest`, real Hyper-V; run IDs in the final report): proofs 1 to 15 all pass in `test-hyperv-runner.ps1`
(17 cases: the arming case, 1 to 15, 14b the uninstall rule, and 12b the merge job probe). Fixes made while getting them to run:

* `Get-RunnerAclText` is `D:P(...)`, not `D:PAI(...)`: Windows reads a freshly made protected list back without the AI flag. The task's
  inline check and `Get-RunnerFolderState` also accept `D:PAI` (an administrator's edit adds AI; who has access does not change).
* `Invoke-StepFunction` unwrapped every answer with `.BaseObject`, which fails in strict mode and, for a `[pscustomobject]`, returns an
  object with no properties; a hashtable or string is unwrapped, a custom object is kept.
* `Get-FileVerdict` reads the file's own folder when it looks for disk chains: a child disk next to its parent, attached to no VM, was
  not found, so a parent could be deleted.
* Cancel tables, from the runner (Msvm_StorageJob JobType): 1 = CreateVirtualHardDisk and 6 = ConvertVirtualHardDisk are cancelable;
  5 = MergeVirtualHardDisk is the merge table. The Replica table stays empty (a hosted runner has no replication job): needs the real host.
* The journal mutex case probes from another process (a mutex is owned by a thread, so the same thread takes it again).
* Proof 5 expects no held boundary after the hash work step (the next step starts at once); proof 7 kills the runner after step two began
  (a restarted runner interrupts an acknowledged entry, by design); proof 15 stops the runner first, since the task runs one instance.
* The workflow runs the runner proofs and the repeated self-test after a failed helper step (`if: !cancelled()`).

## Decided in review (departures from the contract and the plan)

1. **Steps files are `.psm1`**, not `.ps1` (`<package>-steps-<sha8>.psm1`): the runner loads them with `Import-Module -Global`, since the AST
   check bans dot-sourcing and `[scriptblock]::Create` in the runner's source.
2. **Runner source is `ops/runner/_hvrun.ps1`** (underscore: the AST "library" rule keeps it to function definitions) and `work.ps1` is
   merged into it (`Invoke-OpWork`). The task command dot-sources (not `&`) the runner so its functions are global.
3. **`opIds` and `items` are one comma-separated Text parameter** (the framework has no list parameter): `opIds` = GUIDs; `items` =
   `<opId>:<outputIndex>` pairs. Same content as the contract's arrays.
4. **`op_rollback` stores the server's `_registeredVmIds` in a second value `ids` of the entry key** (an entry is capped at 256 KiB, the
   list at 20,000 IDs). `ackAt` is cleared again by `op_resume` and `op_rollback`; that is how the runner tells a resumed entry from one
   that a dead runner left (an acknowledged entry found at start is `runner_stopped`).
5. **Inline entries**: `vm_delete` is journal-only. Its entry has `inline: true` and `runner: {pid, startedAt}`; the runner leaves a live
   owner alone and interrupts it when the owner process is gone. (Extra keys; readers ignore them.)
6. **`op_status`, `op_close`, `hold_release`, `runner_repair` do not call `Import-HyperV`**: they must work with VMMS stopped.
7. **A boot is told by `bootTime` later than the entry's by more than 30 seconds** (WMI boot time drifts by a second or so).
8. **Resume of an interrupted writing step whose job still runs attaches to it**; otherwise it deletes the staged file and runs again.
   A resumed operation keeps `stalledLimitSeconds = ceilingSeconds` (the server does not send `_hold` on Resume).
9. **`Remove-FileSafely` also allows `.avhd`** (lifecycle deleted it before). `Remove-EmptyFolder` in lifecycle keeps its name and calls the
   new `Remove-FolderIfEmpty` (a third deleting helper, for empty folders; the Go lint allows these three).
10. **`job_cancel` is declared tier 2** (the framework has no per-record tier); the server raises it to step-up for a job no record names.
    **Cancel tables** (`ops/src/lib.txt`) are filled from the hosted runner: cancel 1 and 6, merge 5; the Replica table is empty until the real host.
    Any other job is refused `not_allowed`, except class `Msvm_MigrationJob`.
11. **Script size**: scripts that arm the runner carry the runner text (about 220 KB each, three scripts); `op_status` and the rest carry
    hvlib only (about 90 KB).
12. **`Install-OpRunner` refuses `all_signed`** only by machine policy `AllSigned`, as the plan says, although the inline command may not
    be blocked by it (proof X10 on the real host shows which).
13. EasyPatch has no agent version line in the repository to bump.

## Self-test finding (coordinator's extra item)

`scripts/ci/hyperv-standins/self-test.ps1` failed once in the rc.20 release run: "the cases did not catch: a changed reserve". Cause: the
mutation changes `TotalSize / 10` to `/ 20`, but the reserve is `max(10 percent, 20 GiB)`, so on any volume under 200 GiB both give 20 GiB and
no case can tell. The result depended on the runner's disk size. Fix: `Get-VolumeSpace` is a seam in hvlib, and a new case replaces it with a
fixed 1 TiB volume (reserve 100 GiB) and a 100 GiB one (20 GiB); the mutation text follows. A workflow step runs the self-test three times.

## Not done, and why

* **Cancel job-type tables** (see 10), and merge detection by type (merges are refused as `not_allowed` for now).
* **BITS steps** are in the runner (`Read-StepJob`) but not exercised on CI (WP-I owns the first user).
* **SMB open-file refusal** is exercised through the administrative share on the runner; the real two-host case is not.
* **S15 to S19 and X10** (killed runner on the real host, restart events, `TimeBeforeRemoval`, AllSigned): the proof runner's.
* **Planned VMs in `Get-VmFileUse`** use `Msvm_SettingsDefineState`; confirm on the real host (a planned VM from `import_check`).
* The web console for these actions is W1-S-server's. Only `hostops/refusals.ts` (refusal texts) is here.
* `vm_delete`'s `opId` is optional until the server gate sends it; the console must send it, and the gate makes it required.
