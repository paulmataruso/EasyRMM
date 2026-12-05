# Hyper-V Windows CI and the stand-in harness (WP-CI), branch `feat/hyperv-ci`

ADR-0099 phase 0b, plan section 2 (WP-CI) and 3.2. No migration.

## Runner probe (throwaway branch `probe/hyperv-runner`, run 47541770189)

One run of `scripts/ci/hv-probe.ps1` in Windows PowerShell 5.1 on `windows-latest` (Windows Server 2025, build 10.0.26100,
4 logical processors, 16 GiB, itself a VM with `HypervisorPresent` true). The plan assumed a hosted runner has no Hyper-V.
**It has.** The role is installed and running; every item below worked:

| Probe | Result |
|---|---|
| Services | `vmms`, `vmcompute`, `vmicheartbeat` running |
| Module | `Hyper-V` 2.0.0.0 in `C:\Windows\system32\WindowsPowerShell\v1.0\Modules`; features `Microsoft-Hyper-V`, `-Management-PowerShell`, `RSAT-Hyper-V-Tools-Feature` enabled |
| `Get-VMHost` | works; default folders under `C:\ProgramData\Microsoft\Windows\...`; host name is the runner's |
| `Get-VM`, `Get-VMSwitch` | no VMs; one Internal switch `nat` that the image creates |
| `New-VMSwitch -SwitchType Private` and `Internal` | work (an Internal switch adds a host vEthernet adapter) |
| `New-VHD` dynamic (`.vhdx`, `.vhd`), fixed, differencing; `Get-VHD`, `Test-VHD`, `Resize-VHD` | work; paths on `D:\a\_temp` |
| `New-VM` Generation 1 and 2, `-NoVHD`, and Gen 2 with a VHD | work |
| `Set-VM`, `Set-VMProcessor` (incl. `-Reserve`, `-ExposeVirtualizationExtensions`), `Set-VMMemory` (dynamic) | work |
| `Add-VMNetworkAdapter`, `Add-VMDvdDrive`, `Add-VMHardDiskDrive`, `Get-VMIntegrationService` | work |
| `Checkpoint-VM` on a VM that is off, twice with the same name | works; two checkpoints with one name, the second's `ParentSnapshotName` is the first's name |
| `Restore-VMSnapshot`, `Remove-VMSnapshot`, `Rename-VM` | work |
| `Export-VM`, `Compare-VM`, `Import-VM -Copy -GenerateNewId` | work |
| `Start-VM` (Gen 1 and Gen 2, no OS) | **works**: state Running; `Stop-VM -TurnOff` works. No guest, so no heartbeat. |
| `Get-CimInstance -Namespace root\virtualization\v2` (`Msvm_ComputerSystem`, `Msvm_VirtualSystemManagementService`, `Msvm_VirtualEthernetSwitch`), `Invoke-CimMethod ... GetSummaryInformation` | work (return value 0) |
| `Get-VMReplication`, `ClusSvc` | no replication; no cluster service |
| `Remove-VM` of a **running** VM | `InvalidState` (a VM must be turned off first; the probe's cleanup did that) |

Not tried on purpose: an External switch (it would take the runner's only NIC), a guest OS, live migration.

## What changed (for the changelog)

Nothing the operator sees; CI only.

- `scripts/ci/test-hyperv-helpers.ps1`: runs the shared Hyper-V helpers (`hvlib/src/lib.txt`, and a package's `src/lib.txt`)
  on `scripts/ci/hyperv-standins/cases/*.ps1`, against **one backend per process**:
  - `-Backend real`: the runner's own Hyper-V. Cases create VMs, switches, disks and checkpoints named `hvci-*`; they are
    removed in a `finally`, a leftover fails the run, and a workflow step with `if: always()` sweeps `hvci-*` again.
  - `-Backend standin`: the in-memory model, in a fresh PowerShell (`standins.ps1`).
- `scripts/ci/hyperv-standins/`:
  - `harness.ps1`: case runner. A case is `pure` (no Hyper-V call), `hyperv` (same body on whichever backend runs),
    `standin` (only what a runner cannot do) or `real` (only what a stand-in cannot show). **Every result line names the
    backend that ran it**: `ok   [real] ...`, `ok   [stand-in] ...`, `ok   [pure] ...`, `skip [...] ... (needs ...)`.
  - `standins.ps1`: a dynamic module named `Hyper-V` (so `Hyper-V\Get-VM` reaches it), enum types declared with `Add-Type`
    from `enums.txt`, and `Get-CimInstance` / `Invoke-CimMethod` proxies (the `root\virtualization\v2` namespace from the
    model, everything else to the real cmdlets).
  - `enums.txt`: 80 enum types of `Microsoft.HyperV.PowerShell` and `Microsoft.Vhd.PowerShell`, **captured read-only on
    `easyrmm-test-hyperv`** (Server 2025) from the module's own assemblies. The real-backend run has a `real` case that
    compares every one with the runner's real type, name and value, so the list cannot drift.
  - `self-test.ps1`: proves the stand-ins are what `Hyper-V\Get-VM` resolves to and that the backend check refuses when they
    are gone (a real cmdlet answering in their place, or none); runs the cases on the real helpers (pass) and on seven
    deliberately broken copies of `lib.txt` (a changed refusal code, a lookup not by ID, a changed reserve, a repeated
    cursor row, a chain that forgets a parent, enum text without word breaks, a name compared as a pattern); each must make a
    case fail that passes on the real helpers.
  - `cases/hvlib.ps1`: wildcard names (VM and switch), duplicate checkpoint names, enum mapping, error-ID and CIM-code mapping,
    paging and trimming, the space reserve, paths (incl. a junction), `Get-DiskUse` with a template parent in another
    folder, a checkpoint chain and a DVD ISO, the VM list row of a stopped and a started VM, the state guards and `Wait-VmState`,
    adapter and integration-service lookup, `Start-VmmsJob`. Stand-in only: clustered and shielded VMs, busy status, a
    provider job, an external switch.
- `check-winmod-commands.ps1` / `winmod-ast/WinmodCommands.ps1`: `Hyper-V` is imported when installed and is a role module
  (`^(VM|VHD|VFD)`); a **module-qualified name** (`Hyper-V\Get-VM`) is resolved through its own module, and where the module is
  loaded a qualified name it lacks is a finding (a typo). Self-test fixtures cover it.
- `check-winmod-ast.ps1`: the walk is recursive, so `network/revert/*.ps1` (WP-X) is covered with no list to change; it now
  prints how many revert scripts it saw.
- `backend-tests.yml` (Windows job): stand-in harness in 5.1 and 7 (before the module is touched), harness self-test in 5.1 and
  7, real-Hyper-V harness in 5.1 and 7, an `if: always()` cleanup step, `Hyper-V-PowerShell` in the feature install (logged),
  command check with `-RequireModules GroupPolicy,ActiveDirectory,Hyper-V`, and `go test -run HyperVTools` with the service stopped
  and restarted by the test.
- `TestHyperVToolsOnWindows` / new `TestHyperVToolsNoServiceOnWindows` (see below).

## Why `TestHyperVToolsOnWindows` skipped, and the fix

It skipped because it only ran with "the tools present and `vmms` **not** running" (plan 3.2, step 5), and the hosted runner has
`vmms` running. `TestScriptsOnWindows` already ran every script in that state, but the specific assertion (`hyperv_not_running`)
never ran anywhere. Now:

- `TestHyperVToolsOnWindows` runs whenever the tools are present: with the service running each script must get past the
  environment checks and answer the empty request itself (ok, or `invalid_params`, `not_found`, `path_refused`; never
  `module_missing`, `hyperv_not_running`, `os_unsupported`); with the service stopped, `hyperv_not_running`. It skips only on an
  image without the tools.
- `TestHyperVToolsNoServiceOnWindows` **stops the real `vmms`** (an administrator on the runner), asserts every script answers
  `hyperv_not_running`, and starts it again in `t.Cleanup`. It needs `EASYRMM_HYPERV_STOP_VMMS=1`, which the workflow sets; with
  the variable set and no tools or no running service it **fails** rather than skips.

## Proven where

All on `windows-latest` (Server 2025, build 26100), dispatched on the branch:

| What | Result |
|---|---|
| Stand-in harness, Windows PowerShell 5.1 and PowerShell 7.6 | 24 passed, 1 skipped (the `real` parity case), in both |
| Harness self-test, 5.1 and 7 | the stand-ins resolve; with them removed the backend check refuses (it saw the real module answer); the cases pass on the real helpers and fail on all seven broken copies |
| Real-Hyper-V harness, 5.1 and 7 (the module imports **natively** in 7, no compatibility session) | 19 passed, 6 skipped (`standin` cases), in both; nothing left behind (the sweep step found 0) |
| Enum parity | the 9 enums the stand-ins and cases use equal the runner's real types; 1 other differs (`GuestIsolationType` has `OpenHCL=16` on the runner, not in the capture) and is logged, not compared |
| Command check with `Hyper-V` in 5.1 and 7 | 275 scripts pass; qualified names resolve |
| `TestHyperVToolsOnWindows` (service running) | runs, no skip: `inventory`, `vm_list`, `tasks`, `host_browse` answer ok on the empty host; `vm_get` answers `not_found` |
| `TestHyperVToolsNoServiceOnWindows` (service stopped by the test, started again after) | every script answers `hyperv_not_running` |
| `TestHostPathsOnWindows` | now runs on the runner (it used to skip with no service) and passes |
| The enum capture and the case design | read-only on `easyrmm-test-hyperv`; nothing changed there |

Findings worth using in later packages (not done here): a started VM with no OS gets its MAC at once (`00155D...`) and its
heartbeat is `no_contact`; a VM name or switch name can hold `[`, `]` (a wildcard pattern), and the real `Get-VM -Name` then
returns the wrong VMs, which `cases/hvlib.ps1` proves on the real cmdlet; the real error for a missing disk is a
`VirtualizationException` with category `InvalidArgument`, which `Stop-ForHyperVError` maps to `command_failed` (not `not_found`:
decide in WP-L/WP-C whether a missing disk file needs its own check before the call). Because the runner runs real VMs, a later
package can also run its **real script bodies** against real VMs there (the harness's `hyperv` kind is for that); WP-L and the
others add `cases/<area>.ps1` with the same `Case` calls.

## Decided in review

- **Use the runner's real Hyper-V wherever it can do the case; stand-ins only where it cannot** (running guests, external
  switches, clusters, replication, shielded VMs, a provider call that fails). This changes plan 3.2, which assumed none.
  Each case says which backend it used.
- The stand-in module stays (plan 2, M13): needed for those cases, and for any Windows computer without Hyper-V (a developer's).
- The harness runs one backend per fresh process, never both: the real module and the stand-ins declare the same enum types.
- The enum list is data (`enums.txt`), captured once from the real host and checked against the real type on every runner run.
- The stand-in never claims more than the cases use: it implements the cmdlets and parameters the cases call, with the real
  names, and the real behaviours a case depends on (a name is a wildcard pattern; an unknown ID writes an error; a checkpoint
  makes a differencing disk).

## Not done, and why

- An External switch, a guest OS and live migration are not run on the runner (they would cut its network or need an OS image);
  they stay with the stand-ins and the proof runner (`easyrmm-test-hyperv`).
- A `revert` script (WP-X) must satisfy the AST rules for scripts (stdin parameters, strict mode); a scheduled-task script that
  reads no stdin will need its own rule or exemption in `WinmodAst.ps1`. WP-X decides; WP-CI only makes sure the folder is walked.
- Plan step 7 (agent tests for `agent/hyperv`) needs no change: `go test ./agent/...` already runs on this job.
