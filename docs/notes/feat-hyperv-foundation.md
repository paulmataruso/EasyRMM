# Hyper-V foundation (WP1), branch `feat/hyperv-foundation`

ADR-0099 phase 0a. Migration prefix `98100` (the integrator renumbers).

## What changed (for the changelog)

- The agent reports a new role `hyperv` when the Virtual Machine Management service (`vmms`) is installed on a server,
  running or not. `ClusSvc` is read too.
- New module `hyperv` with four permissions: `hyperv.view` and `hyperv.operate` (Technician and above),
  `hyperv.manage` and `hyperv.destroy` (Site Administrator and above).
- Migration `98100_hyperv_module.sql` adds `hyperv` to the three module check constraints.
- `server/internal/winmod/hyperv/`:
  - `hvlib`: constructors `Read`, `Change`, `Tier2`, `Tier3`, `DeviceSubject`; parameter types (`VMID`, `VMName`,
    `NewName`, `Path`, paging); `CheckNewName`, `CheckPath`; `GuardNotClustered`; keep and wait constants; shared result
    types. `hvlib/src/head.txt` and `src/lib.txt` hold every shared PowerShell helper of plan 5.1.
  - `gen.sh`: data-driven (`*/src/*.body`), `--check` mode, byte-identical output.
  - `core`: `status`, `inventory`, `vm_list`, `vm_get`, `tasks`, `host_browse`, `tools_install`.
  - `hyperv.go`: the aggregator; `app.go` has the catalog and alert registration lines.
- Console: a **Hyper-V** device tab (Overview, Virtual machines with paging, search and a row menu, VM detail with
  Summary, Tasks), a file browser dialog, a task toast, and `roles/kit.tsx` now takes an optional `subject`.

## Proven where

| What | Where |
|---|---|
| Role detection, permissions per role | Go unit tests |
| Catalog table (tier, step-up, permission, timeout, freshness, schedule), pins, `gen.sh --check`, `TestNoNameLookups`, no message matching, refusal texts, name and path checks with `* ? [ ] ` quotes controls`, short names, Hyper-V default folder, `GuardNotClustered` | Go unit tests (Linux) |
| Real output of all seven scripts | **Read on the real host** `easyrmm-test-hyperv` (read-only, staged in `C:\Windows\Temp\EasyRMM-wp1-*`, deleted): `core/testdata/real/` |
| Helpers: `Get-DiskUse` on a chain with a checkpoint, `Test-HostPath` cases, `Limit-Page` cursor and size cut, `Get-TargetVm/Adapter/Integration/Checkpoint/Switch`, `Get-SpaceReserve`, `Get-JobResult` on synthetic values | Read on the real host (a throw-away body, not committed) |
| `TestScriptsOnWindows`, `TestHyperVToolsOnWindows`, `TestHostPathsOnWindows` | Windows CI (dispatched on the branch) |
| Module off, devscope, Technician vs Site Admin vs Org Admin, tools_install confirm and step-up, migration Up/Down | Integration tests written, **not run locally** (no PostgreSQL I may use); to be run by CI |
| Web: tab rule, overview alerts, install confirm, paging, debounce, menus, deep link, empty and offline states, Tasks | vitest |

The AST check (`check-winmod-ast.ps1`) cannot run locally (no `pwsh`); it ran on Windows CI. PSScriptAnalyzer flagged
`Sort-Rows` (unapproved verb); it is now `Get-SortedRows`.

## Decided in review

- Real hosted `windows-latest` runners **do** have the Hyper-V tools and a running `vmms` here (plan 3.2 assumed not).
  The Windows test therefore reads `status` first and asserts what it says.
- `tasks` also reads `Msvm_StorageJob` (disk jobs), not only `Msvm_ConcreteJob`: the code wins over the plan, since
  VHD operations are storage jobs. Rows carry `type` (display text) and `typeCode`.
- `Test-HostPath` also allows `ProgramData\Microsoft\Windows\Virtual Hard Disks`, the host's default disk folder, which
  sits under the blocked `ProgramData\Microsoft`.
- Paths are `Text` parameters with `hvlib.CheckPath`, not `winmod.Path`, because the framework's `Path` ignores `Check`
  and does not refuse `[ ] `` `.
- `inventory` is cut at 450 VMs **or** 58,000 bytes, whichever comes first (450 rows would exceed the 64 KiB result limit).
- `GuardNotClustered` trusts an inventory up to 2 hours old.
- `vm_list` state filter values: all, running, off, saved, paused, other.
- `host_browse` with no path returns volumes and Hyper-V's default folders.
- `status.cluster.node` is true when `ClusSvc` exists and `HKLM:\Cluster` names a cluster.
- Hyper-V helper functions that would be unapproved verbs are named with approved ones.

## Where to set the WP-F fields once they land

`core/core.go` (and `hvlib` for the Wait constants, already defined and unused):

- `tools_install`: `Invalidates` = all, `Wait: hvlib.WaitTier3`.
- Reads (`status`, `inventory`, `vm_list`, `vm_get`, `tasks`, `host_browse`): no `Wait`, no `Invalidates`.
- Every later change action: `Wait: hvlib.WaitChange` (tier 1 and 2) or `hvlib.WaitTier3`, and its `Invalidates` from the
  Drops column. The catalog builder check that names must be actions of the module is WP-F's.

## Not done, and why

- Plan items owned by other packages: lifecycle, create, settings, checkpoints, storage, networking, transfer, host
  settings and service restart, health, replication, console, ISO download, events, alerts (`AlertKinds` is empty).
- Overview has no host-settings card and no "Restart Hyper-V service" button (WP-H owns `host_set`/`service_restart`),
  and no "Open Hyper-V Manager" button.
- `vm_get`'s `integrationServices[].status` is empty for a VM that is off (Hyper-V reports no status then).
- Stand-in harness, `Hyper-V` in `-RequireModules`, and the CI probe (WP-CI) are not here.
- Integration tests need a CI run; `hyperv.vm_get` cluster guard is unit-tested only because no foundation action
  carries it (the first change action in WP-L does).
- Guards on shielded VMs on the server side need `shielded` in the inventory; the script refuses them.
- `lib.txt` is not frozen yet by this branch; it changed once after the first push (`Sort-Rows` rename, error-code fix in
  `vm_get`). The integrator freezes it after the walking skeleton.
