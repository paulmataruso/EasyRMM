# ADR-0099: Managing Hyper-V hosts from the console

* Status: Proposed (2026-12-05, after an independent review); being built. The first slice (host overview, VM list and detail, Tasks, lifecycle and Hyper-V events) is in 1.0.0-rc.20; wave 1 (create, settings, checkpoints, disks, switches, export, import and move, host settings and health) is in 1.0.0-rc.41; the rest is not yet released.
* Asked for by the owner (2026-12-05): "I also want a full build out for a hyper-v module. We should be able to fully
  manage a hyper-v server via our UI." Those words, and the owner's two answers on the test host's networks, are the
  only owner decisions here; everything marked *decided in review* can be overturned by the owner.
* Builds on: ADR-0073 (winmod framework, native executor as amended by ADR-0081), ADR-0076 (risk tiers, roles),
  ADR-0077 (a module may install its management tools), ADR-0055 (step-up), ADR-0060/0068 (log collection, detections,
  Event viewer presets), ADR-0069 (one row menu), ADR-0072, ADR-0026 (remote sessions), ADR-0090 (automatic revert
  unless kept), ADR-0066 (a match is proposed, never made silently).
* Amends: ADR-0073 (three `Action` fields: Invalidates, Wait, Quick; one placement row: a Hyper-V device tab);
  ADR-0076 (graceful shut down and restart of a VM are tier 2; installing Hyper-V's PowerShell tools follows ADR-0077).
```

### Context

A Hyper-V host is a Windows Server with the Hyper-V role. Today operators use Hyper-V Manager over the host's desktop
or PowerShell through the script runner. The owner wants the console to do the job.

**What "fully manage" covers:** everything an administrator does day to day on one host: see the host and every VM,
run their lifecycle, create and change VMs, checkpoints, switches, disks, export and import, metering, integration
services, replication health, a console picture and keyboard, and alerts.

**What it does not cover (said in the tab, never silently left out):**
* Installing or removing the Hyper-V role itself, which needs a restart. Only the PowerShell tools can be installed.
* Anything through another computer: live migration and Replica set-up come later.
* Cluster-managed VMs are read only.
* Shielded VMs are read only, with no console.
* A full interactive console.
* Windows Server before 2016, and Windows 10/11 clients.

**Rights.** The agent runs as SYSTEM, which is all Hyper-V needs locally.

### Decision

#### In short
1. A module `hyperv` on ADR-0073's framework, offered where the agent reports role `hyperv`, on by default, toggled
   per organization and site.
2. Its own device tab **Hyper-V**, with `Segmented` sections like the Roles tab.
3. Four permissions: `hyperv.view`, `hyperv.operate`, `hyperv.manage`, `hyperv.destroy`. The console uses
   `device.remote_desktop`.
4. ADR-0076's tiers: tier 2 = typed name; tier 3 = typed name + step-up.
5. 73 fixed actions in sub-packages of `server/internal/winmod/hyperv/`. Scripts are built by one data-driven
   `gen.sh`. Two console actions are native agent code.
6. **Address by ID.** VMs, switches, checkpoints, adapters, disks-on-a-VM and integration services are found by their
   IDs. A name is only ever compared with `-eq`, and exactly one match is required.
7. **No script waits on Hyper-V for long.** Any operation that can take more than about a minute is started as a
   VMMS job and followed in **Tasks**. It survives agent restarts and updates.
8. **Hard guards** that are never relaxed:
   * no change to a clustered or shielded VM;
   * no switch change touching an adapter the host uses without step-up and an automatic revert;
   * no deletion or merge of any disk in any VM's or checkpoint's chain;
   * a free-space reserve on every volume;
   * local paths only, never system folders.
9. Alerts: six module kinds from an hourly read, plus one log detection (off by default until proven).

#### 1. Identity, detection, minimum version, permissions

**Role.**
* `agentproto.RoleHyperV = "hyperv"`.
* `agent/roles` reads services `vmms` and `ClusSvc`. `Evaluate` reports `hyperv` as `present` when `vmms` is
  installed, running or not, on a server product type (`ServerNT`, `LanmanNT`). A stopped service therefore keeps the
  module, and its alert works.

**Minimum version.**
* Build 14393 (Server 2016). On an older build every script answers `os_unsupported`.
* `hyperv.status` still answers, with `supported: false`, and the tab explains it. No new role state is needed.
* Per-action notes:
  * `CaptureLiveState` export of a running VM and `InitiateReboot` are proven on Server 2025 only.
  * Server 2016–2022 are unproven, and the ADR's "Proven" list says so.

**Module.**
* `modules.HyperV = "hyperv"`, with catalogue entry `{HyperV, "Hyper-V", agentproto.RoleHyperV, rbac.PermHyperVView}`.
* A migration adds `'hyperv'` to the three module check constraints, based on 00114's list.

**Permissions** (Go only, as `rbac.go` defines all roles; no migration):

| Permission | Technician | Site Admin | Org Admin | Gives |
|---|---|---|---|---|
| `hyperv.view` | yes | yes | yes | every read |
| `hyperv.operate` | yes | yes | yes | start, save, pause, resume, shut down, restart, turn off and reset (tier 3, step-up), checkpoint create and rename |
| `device.remote_desktop` (existing) | yes | yes | yes | console picture and keys (Permission and SensitivePermission) |
| `hyperv.manage` | no | yes | yes | create, settings, devices, switches, disks, export, import, move, host settings, tools install, replication actions, ISO download |
| `hyperv.destroy` | no | yes | yes | delete VM, apply checkpoint, delete checkpoint, remove switch, shrink, merge or delete disk, vTPM off, version upgrade |

* *Decided in review:* a Technician may turn off or reset a hung VM, with step-up.
* Checkpoint deletion is `hyperv.destroy`, like `backup.destroy`: a deleted checkpoint is a lost restore point.
* DNS and DHCP management are Site Admin (`rbac.go:358-366`), and `hyperv.manage` follows them.

#### 2. Risk tiers (ADR-0076, with one amendment)

| Tier | Here | Confirmation | Step-up |
|---|---|---|---|
| 0 Read | every read | none | no |
| 1 Routine | start, save, pause, resume, checkpoint create and rename, create VM, new or copied disk, convert, compact, export, internal or private switch create, metering, DVD, keys | none | no |
| 2 Change | shut down, restart, settings, disk and adapter changes, switch rename, notes and internal↔private, disk expand, import, storage move, host settings, service restart, replication suspend | `"<action>:<subject>"`, with the subject typed | no |
| 3 Destroy | turn off, reset, delete VM, apply or delete checkpoint, every switch change touching a host-used adapter, remove switch, shrink, merge or delete disk, vTPM off, version upgrade, tools install | as tier 2 | **yes** (401 `step_up_required` until done) |

*Decided in review (ADR-0076 amendment):* graceful shut down and restart are tier 2. They are clean and Start undoes
them. They can only ever shut down, never turn off (§5.2).

**Subjects.**
* A VM action's subject is the parameter `vmName`. The script finds the VM by `vmId` and refuses `vm_renamed` if its
  name is no longer `vmName`.
* Switch, disk and checkpoint actions carry the object's ID and its name or path, which is the subject, checked the
  same way.
* `host_set`, `service_restart` and `tools_install` use `device` with `SubjectIsDeviceName`.
* Where one cmdlet has a safe and an unsafe use, there are two actions, so tiers stay static.

#### 3. Reading state, snapshots, queues and offline

**Snapshot reads** are shown at once and refreshed by the tab (ADR-0073 §5).
* The VM list refreshes only the page on screen, every 30 s.
* Tasks refreshes every 5 s while a task it started is running.
* `modsnap` already starts no read for an offline device (`modsnap.go:181-206`).

**Scheduled reads** run hourly, with no parameters: `status`, `inventory`, `health`.

**`Invalidates` (new `winmod.Action` field, WP-F).**
* A successful change drops only the snapshots of the actions named there. An action with `Changes` and no
  `Invalidates` keeps today's behaviour and drops all of the module's snapshots (`jobs/winmod.go:480-483`).
* Hyper-V changes never drop `status`, `inventory` or `health`, so the cluster guard and the alerts keep their data.
  The catalogue's "Drops" column is checked by a table-driven test.

**`Wait` (new field, WP-F)** is how long a job may wait for its computer: at most the framework's 30 minutes, or
10 minutes with a secret.
* Hyper-V changes: 5 minutes.
* Tier 3: 2 minutes.
* Console: 15 seconds.
* The console also disables tier 2 and tier 3 actions and the console while the device is offline, and says why.

**`Quick` (new field, WP-F)** puts a native action whose timeout is 30 s or less on the agent's quick lane. The agent
already picks the lane from the payload (`agent/jobs/worker.go:403`). This applies to the console only.

**Large hosts.**
* `vm_list` runs:
  * one `Hyper-V\Get-VM`;
  * one `Get-CimInstance Msvm_VirtualSystemSettingData` for BIOS serials (realized settings only);
  * one `Get-VMNetworkAdapter -All` for MACs.
* There are no per-VM calls and no IP addresses, which are shown in `vm_get`. P-L4 measures whether IPs are cheap
  enough to add.
* Sort by name then ID. The filter is `.StartsWith(…, OrdinalIgnoreCase)` and a state enum, the cursor is the last
  name and ID, the page size is 1–100 (default 50), and the result is trimmed to 58,000 bytes.
* The console debounces the filter by 500 ms.
* `inventory` holds about 450 VMs, then says `truncated` and `total`. Guards then fall back to the script's own check.

**Long operations.**
* Export, import, storage move, disk create (fixed), copy, convert, compact, expand, shrink and merge, and checkpoint
  create, apply and delete start a VMMS job through CIM:
  * `Msvm_VirtualSystemManagementService` `ExportSystemDefinition`, `ImportSystemDefinition`/`RealizePlannedSystem`;
  * `Msvm_VirtualSystemSnapshotService` `CreateSnapshot`, `ApplySnapshot`, `DestroySnapshot`, `DestroySnapshotTree`;
  * `Msvm_ImageManagementService` `CreateVirtualHardDisk`, `ConvertVirtualHardDisk`, `CompactVirtualHardDisk`,
    `ResizeVirtualHardDisk`, `MergeVirtualHardDisk`;
  * `Msvm_VirtualSystemMigrationService` `MigrateVirtualSystemToHost` (storage only, to this host).
* The script returns the job's ID within seconds, so the EasyRMM run has succeeded. Tasks (`Msvm_ConcreteJob`) shows
  progress and the end. Agent restarts and updates do not touch it.
* State changes use `Msvm_ComputerSystem.RequestStateChange` and wait at most 60 s for the end state before returning
  the row as it is.
* A second operation on a VM or disk that VMMS is still working on is refused as `vm_busy` or `vhd_busy`. The check
  reads the VM's secondary operational status (an enum) or the disk's lock, not EasyRMM's run table, because
  `OneAtATime` only counts EasyRMM runs (`jobs/winmod.go:607-610`).
* Agent slots: reads are at most 180 s and changes at most 180 s, except `vm_create` (600 s), `vm_delete` (600 s) and
  `iso_download_finish` (1800 s, hashing).
* An agent update waits up to 10 minutes for running scripts (`agent/update/update.go:42-43`). Nothing here holds it
  longer than one of those.

#### 4. Action catalogue

**Column key:**
* **W:** wave.
* **Tier:** F = snapshot freshness, S = hourly schedule.
* **Perm:** v view, o operate, m manage, d destroy, rd `device.remote_desktop`.
* **T:** timeout in seconds.
* **Wait:** queue expiry (default 30 m for reads).
* **Drops** (`Invalidates`):
  * `vm` = vm_list, vm_get, tasks;
  * `ck` = checkpoint_list, vm_get, vm_list, tasks;
  * `dk` = vhd_list, vm_get, tasks;
  * `sw` = switch_list, vm_get;
  * `st` = status;
  * `rp` = replication_list, vm_get;
  * `all` = every Hyper-V snapshot.

**Common refusals** (every script, from `hvlib`): `module_missing`, `hyperv_not_running`, `os_unsupported`,
`not_found`, `vm_renamed`, `clustered_vm`, `shielded_vm`, `vm_state`, `vm_must_be_off`, `vm_busy`, `access_denied`,
`insufficient_space` (reserve, §5.7), `command_failed` (with Hyper-V's message as display text only).

**Calling conventions:**
* Every cmdlet is module-qualified (`Hyper-V\Get-VM`).
* Objects are piped from their ID lookup, never named: `Hyper-V\Get-VMSwitch -Id $id | Hyper-V\Remove-VMSwitch -Force`.

**Foundation (WP1) and lifecycle (WP-L), wave 1: the walking skeleton**

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `status` | 1 | 0 F5m S1h | v | 60 | | | without the Hyper-V module: `vmms`/`ClusSvc` state, `HKLM:\Cluster` name, OS build, Server Core, `Get-WindowsFeature Hyper-V-PowerShell`, `HypervisorPresent`; with it: `Get-VMHost`, counts by state enum, volumes of the default paths, default config version, Replica server, migration settings | none (reports `tools: missing`, `supported: false`) |
| `inventory` | 1 | 0 F5m S1h | v | 180 | | | `Get-VM`; realized `Msvm_VirtualSystemSettingData` (`BIOSSerialNumber`, `BIOSGUID`, matched by `VirtualSystemIdentifier`); `Get-VMNetworkAdapter -All` MACs | |
| `vm_list` | 1 | 0 F30s | v | 120 | | | §3 | |
| `vm_get` | 1 | 0 F1m | v | 60 | | | `Get-VM -Id` + processor, memory, firmware or BIOS, security, disks (`Get-VHD`), DVD, adapters + VLAN + IPs, integration services (ID, enabled, `PrimaryOperationalStatus`), metering, replication, checkpoint count, VMMS job in progress | |
| `tasks` | 1 | 0 F1m | v | 30 | | | `Msvm_ConcreteJob`: running, or finished in the last hour: ID, type, VM, percent, state enum, start, error code | |
| `host_browse` | 1 | 0, not stored | m | 60 | | | volumes with free space; or one folder: sub-folders and .iso .vhd .vhdx .avhdx .vmcx, 500 entries at most | `path_refused` |
| `tools_install` | 1 | 3 | m | 900 | 2m | all | `Install-WindowsFeature Hyper-V-PowerShell` (no restart); answers without importing the module | `already_installed`, `not_server` |
| `vm_start` | 1 | 1 | o | 120 | 5m | vm | `RequestStateChange(2)`, wait ≤ 60 s | `insufficient_memory` (CIM 32778 / error ID), `hypervisor_not_running` |
| `vm_save` | 1 | 1 | o | 120 | 5m | vm | `RequestStateChange(6)` | |
| `vm_pause` | 1 | 1 | o | 60 | 5m | vm | `RequestStateChange(9)` | |
| `vm_resume` | 1 | 1 | o | 120 | 5m | vm | from Paused: `RequestStateChange(2)` | |
| `vm_shutdown` | 1 | 2 | o | 180 | 5m | vm | first the Shutdown service (by GUID) must be enabled with `PrimaryOperationalStatus` OK; then `Msvm_ShutdownComponent.InitiateShutdown(Force=$true, Reason)` ("force" closes guest applications; it never turns off); wait ≤ 120 s | `no_integration` |
| `vm_restart` | 1 | 2 | o | 180 | 5m | vm | same check; `Msvm_ShutdownComponent.InitiateReboot`; if the method is absent, `not_supported` (never `Restart-VM -Force`) | `no_integration`, `not_supported` |
| `vm_turn_off` | 1 | 3 | o | 120 | 2m | vm | `RequestStateChange(3)` | |
| `vm_reset` | 1 | 3 | o | 120 | 2m | vm | `RequestStateChange(11)` | |
| `vm_delete` | 1 | 3 | d | 600 | 2m | vm, dk, sw, checkpoint_list | must be Off; collects the VM's chains with `Get-DiskUse` **before** `Remove-VM -Force`; with `deleteFiles`, deletes each file of the VM's chains (base, .avhdx, checkpoint disks) that no other VM or checkpoint uses, stops at the first shared ancestor, never ISOs, then the VM folder if empty; returns deleted and kept files | `vm_running`, `replication_enabled` |

**Create (WP-C), wave 1; ISO download (WP-I), wave 2**

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `vm_create` | 1 | 1 | m | 600 | 5m | vm, dk, sw | `New-VM -NoVHD` with Notes marker `EasyRMM:creating:<runId>` first; disk = new dynamic, existing, differencing from a parent, or none (a fixed or copied disk is made first by `vhd_create`/`vhd_copy`, §5.6); processor, memory, adapter (`Connect-VMNetworkAdapter -VMSwitch` object), VLAN, DVD + ISO, firmware (Secure Boot, template, boot order), key protector + vTPM, automatic actions, checkpoint type, optional start; **clears the marker last**; on failure removes what it made in this run (the VM and disks it created) | `exists` (name), `insufficient_memory`, `path_refused`, `switch_missing`, `iso_missing`, `vhd_in_use`, `not_supported` (Gen 1 with Secure Boot or TPM), `version_unsupported` |
| `iso_download` | 2 | 1 | m | 60 | 5m | | starts a SYSTEM BITS job `EasyRMM ISO <downloadId>` (https; proxy: WinHTTP/auto-detect) to `<folder>\<file>.partial`; size from the server's reply checked against the reserve | `url_refused`, `exists`, `insufficient_space`, `too_large` (> 16 GiB) |
| `iso_downloads` | 2 | 0 F30s | v | 30 | | | EasyRMM's BITS jobs: bytes, total, state | |
| `iso_download_finish` | 2 | 1 | m | 1800 | 5m | dk | `Complete-BitsTransfer`, SHA-256 of the file, rename on match, delete on mismatch | `hash_mismatch`, `not_transferred` |
| `iso_download_cancel` | 2 | 1 | m | 60 | 5m | | `Remove-BitsTransfer`, delete the partial | |

**Settings, integration services, metering (WP-SET), wave 1.** All take `vmId` and `vmName`, and are found by ID.
Results carry `old` and `new` as compact JSON **text** of at most 3,900 characters, and `AuditFromResult: ["old","new"]`
(the audit copies only text and numbers: `jobs/winmod.go:569-589`).

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `vm_set_general` | 1 | 2 | m | 120 | 5m | vm | `Rename-VM`, `Set-VM -Notes -AutomaticStartAction -AutomaticStartDelay -AutomaticStopAction -CheckpointType -AutomaticCheckpointsEnabled -SnapshotFileLocation -SmartPagingFilePath` | `exists`, `vm_must_be_off`; a rename (`newName`, also **Rename…** in the VM's menu) also `vm_operation_open` |
| `vm_set_processor` | 1 | 2 | m | 120 | 5m | vm | `Set-VMProcessor -Count -Reserve -Maximum -RelativeWeight -CompatibilityForMigrationEnabled -ExposeVirtualizationExtensions` | `vm_must_be_off` |
| `vm_set_memory` | 1 | 2 | m | 120 | 5m | vm | `Set-VMMemory -DynamicMemoryEnabled -StartupBytes -MinimumBytes -MaximumBytes -Buffer -Priority` | `vm_must_be_off`, `memory_rule` |
| `vm_set_firmware` | 1 | 2 | m | 120 | 5m | vm | Gen 2 `Set-VMFirmware`; Gen 1 `Set-VMBios -StartupOrder` | `vm_must_be_off` |
| `vm_tpm_enable` | 1 | 2 | m | 120 | 5m | vm | `Set-VMKeyProtector -NewLocalKeyProtector` if none, `Enable-VMTPM` | `vm_must_be_off`, `not_supported` |
| `vm_tpm_disable` | 1 | 3 | d | 120 | 2m | vm | `Disable-VMTPM` | `vm_must_be_off` |
| `vm_upgrade_version` | 1 | 3 | d | 300 | 2m | vm | `Update-VMVersion -Force` | `vm_must_be_off`, `already_latest` |
| `vm_integration_set` | 1 | 2 | m | 60 | 5m | vm | the service whose `Id` ends with the given GUID (`-eq` on the suffix): `Enable-`/`Disable-VMIntegrationService -VMIntegrationService $obj` | `not_found` |
| `vm_metering_set` | 1 | 1 | m | 60 | 5m | vm | `Enable-`/`Disable-`/`Reset-VMResourceMetering -VM $vm` | |

**Checkpoints (WP-CK), wave 1**

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `checkpoint_list` | 1 | 0 F1m | v | 120 | | | `Get-VMSnapshot -VM $vm`: ID, name, parent ID, `SnapshotType` as reported, created; the VM's `ParentCheckpointId` ("Now"); 500 at most | |
| `checkpoint_create` | 1 | 1 | o | 120 | 5m | ck | `CreateSnapshot` job (the VM's checkpoint type); returns job ID and `lowSpace` when the volume is under the reserve | `checkpoints_disabled` |
| `checkpoint_rename` | 1 | 1 | o | 60 | 5m | ck | `Get-VMSnapshot -Id` \| `Rename-VMSnapshot -NewName` | |
| `checkpoint_delete` | 1 | 3 | d | 120 | 2m | ck | `DestroySnapshot`, or `DestroySnapshotTree` with `subtree` | `replica_checkpoint` (Replica types belong to Replica). Recovery types are allowed, with the dialog's warning that a backup product made them |
| `checkpoint_apply` | 1 | 3 | d | 180 | 2m | ck | with `saveCurrent` (default on): `CreateSnapshot` of now, then `ApplySnapshot`. A running VM is allowed; the dialog says it stops and returns to the checkpoint | `replica_checkpoint` |

**Storage: disks and a VM's drives (WP-ST), wave 1.**
* Paths use the winmod `Path` type. The `hvlib` check also refuses `[ ] ` (backtick).
* `Test-HostPath` must pass (§5.8).
* Files are addressed with `-LiteralPath`.

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `vhd_list` | 1 | 0 F1m | v | 120 | | | folder (default VHD path): .vhd .vhdx .avhdx .iso, `Get-VHD` each, use from `Get-DiskUse`; 200 at most | `path_refused` |
| `vhd_get` | 1 | 0, not stored | v | 60 | | | `Get-VHD -Path`, `Test-VHD`, chain and use from `Get-DiskUse` | |
| `vhd_create` | 1 | 1 | m | 120 | 5m | dk | `CreateVirtualHardDisk` job: dynamic, fixed, or differencing (parent) | `exists`, `parent_missing` |
| `vhd_copy` | 1 | 1 | m | 120 | 5m | dk | `ConvertVirtualHardDisk` to the same type and format at a new path (a VMMS copy) | `exists` |
| `vhd_convert` | 1 | 1 | m | 120 | 5m | dk | `ConvertVirtualHardDisk` to another type or format; the source is kept | `vhd_in_use`, `exists` |
| `vhd_compact` | 1 | 1 | m | 120 | 5m | dk | `CompactVirtualHardDisk`, mode Pretrimmed or Prezeroed (the dialog explains both; Full on a detached disk acts as Prezeroed); detached dynamic or differencing only; never mounts a guest disk | `vhd_in_use`, `not_dynamic` |
| `vhd_expand` | 1 | 2 | m | 120 | 5m | dk | `ResizeVirtualHardDisk` larger; live only for VHDX on SCSI | `not_larger`, `vhd_in_use` |
| `vhd_shrink` | 1 | 3 | d | 120 | 2m | dk | `ResizeVirtualHardDisk` to ≥ minimum; VHDX; detached | `below_minimum`, `vhd_in_use` |
| `vhd_merge` | 1 | 3 | d | 120 | 2m | dk | `MergeVirtualHardDisk` child into ancestor | `checkpoint_chain`, `vhd_in_use`, `vhd_is_parent` |
| `vhd_delete` | 1 | 3 | d | 60 | 2m | dk | `Remove-Item -LiteralPath` of one .vhd, .vhdx or .iso that `Get-DiskUse` finds in no chain and no DVD | `vhd_in_use`, `vhd_is_parent`, `path_refused` |
| `vm_disk_attach` | 1 | 2 | m | 120 | 5m | vm, dk | `Add-VMHardDiskDrive -VM $vm -ControllerType SCSI` next free location (Gen 1: IDE when off) | `vm_must_be_off`, `vhd_in_use` |
| `vm_disk_detach` | 1 | 2 | m | 120 | 5m | vm, dk | drive found by controller and location, `Remove-VMHardDiskDrive -VMHardDiskDrive $obj`; file kept | `boot_disk` |
| `vm_dvd_set` | 1 | 1 | m | 60 | 5m | vm, dk | `Set-VMDvdDrive -VMDvdDrive $obj -Path` or eject; add one if none | `iso_missing`, `vm_must_be_off` |

**Networking: switches and a VM's adapters (WP-N), wave 1.**
* `switch_list` takes an optional `serverHost` (DNS name or IP), which the console fills with its own host name. It
  is used only to mark the adapter that reaches EasyRMM.

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `switch_list` | 1 | 0 F1m | v | 60 | | | switches (ID, name, type, bound adapter, AllowManagementOS, VM count, notes, SET flag); physical adapters with `hostUsed` and reasons (§5.4); pending revert from the registry | |
| `switch_create` | 1 | 1 | m | 120 | 5m | sw | `New-VMSwitch -Name -SwitchType Internal\|Private` | `exists` |
| `switch_set` | 1 | 2 | m | 120 | 5m | sw | by ID: rename and notes on any switch; type Internal↔Private only | `external_type_change` (type, adapter or sharing changes of an External switch are `switch_change_external`), `exists`, `clustered_host` (rename) |
| `switch_remove` | 1 | 3 | d | 120 | 2m | sw, vm | by ID: Internal, Private, or External on an adapter the host does not use | `switch_in_use` (count), `would_cut_off_host` (External on a host-used adapter: use `switch_remove_external`), `clustered_host` |
| `vm_nic_add` | 1 | 2 | m | 120 | 5m | vm, sw | `Add-VMNetworkAdapter -VM $vm`, then `Connect-VMNetworkAdapter -VMSwitch $sw` | `vm_must_be_off` (Gen 1) |
| `vm_nic_remove` | 1 | 2 | m | 120 | 5m | vm, sw | adapter by ID, `Remove-VMNetworkAdapter -VMNetworkAdapter $obj` | `vm_must_be_off` (Gen 1) |
| `vm_nic_set` | 1 | 2 | m | 120 | 5m | vm, sw | adapter by ID: connect (`-VMSwitch` object) or disconnect, VLAN access/untagged, static or dynamic MAC, MAC spoofing, DHCP and router guard | `vm_must_be_off` (static MAC), `switch_missing` |

**External switches on host-used adapters (WP-X), wave 2.** All are tier 3 with step-up, and all go through the
revert (§5.4).

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `switch_create_external` | 2 | 3 | m | 180 | 2m | sw | arm revert (when the adapter is host-used), `New-VMSwitch -NetAdapterInterfaceDescription <from adapter ID> -AllowManagementOS` | `team_member`, `adapter_vlan_tagged`, `adapter_bound`, `revert_unavailable`, `revert_pending`, `exists`, `clustered_host` |
| `switch_change_external` | 2 | 3 | d | 180 | 2m | sw, vm | by ID: type External→Internal or Private (unbinds the NIC), or AllowManagementOS on/off; arm revert when its adapter is host-used | as above |
| `switch_remove_external` | 2 | 3 | d | 180 | 2m | sw, vm | by ID; arm revert when its adapter is host-used; then remove | `switch_in_use` unless `disconnectVms`, as above |
| `switch_keep` | 2 | 1 | m | 60 | 5m | sw | marks revert `revertId` kept, removes its task and files | `revert_unknown` (already kept or reverted) |

**Transfer (WP-T), wave 1**

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `vm_export` | 1 | 1 | m | 120 | 5m | vm | `ExportSystemDefinition` job (`CaptureLiveState` for a running VM) | `exists`, `insufficient_space` |
| `checkpoint_export` | 1 | 1 | m | 120 | 5m | ck | `ExportSystemDefinition` of the checkpoint | same |
| `import_check` | 1 | 0, not stored | m | 300 | | | `ImportSystemDefinition` into a planned VM + `ValidatePlannedSystem`: name, generation, version, disks, incompatibilities (code, message); the planned VM is then destroyed | `version_unsupported` |
| `vm_import` | 1 | 2 | m | 180 | 5m | vm, dk, sw | planned VM in place, keep ID (`register`) or `GenerateNewSystemIdentifier` (`newId`, to prove: P-T3); adapters with a missing switch connected to `switchId` or left disconnected; `RealizePlannedSystem` job | `import_incompatible`, `exists` (ID already registered) |
| `vm_move_storage` | 1 | 2 | m | 120 | 5m | vm, dk | `MigrateVirtualSystemToHost` storage-only to this host, new folder | `insufficient_space`, `path_refused` |

**Host, service, health (WP-H), wave 1**

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `host_set` | 1 | 2 (device) | m | 120 | 5m | st | `Set-VMHost` paths, NUMA spanning, enhanced session, migration limits, authentication and performance; `Enable-`/`Disable-VMMigration`; `Add-`/`Remove-VMMigrationNetwork` (one CIDR) | `path_refused`; result flag `restartNeeded` (NUMA) |
| `service_restart` | 1 | 2 (device) | m | 120 | 5m | all | `Restart-Service vmms` | `clustered_host` |
| `health` | 1 | 0 F5m S1h | v | 300 | | | vmms state; one `Get-VM` (state, heartbeat and replication health as enums, automatic start); one `Get-VMSnapshot -VM (all)` oldest per type except Replica types; counts + 20 offenders per kind | |

**Replication (WP-R), wave 2**

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `replication_list` | 2 | 0 F5m | v | 120 | | | `Get-VMReplication`, `Measure-VMReplication`, paged like `vm_list` | |
| `replication_suspend` | 2 | 2 | m | 120 | 5m | rp | `Suspend-VMReplication -VM $vm` | `not_replicated` |
| `replication_resume` | 2 | 1 | m | 120 | 5m | rp | `Resume-VMReplication -VM $vm` | `not_replicated` |
| `replication_reset_stats` | 2 | 1 | m | 60 | 5m | rp | `Reset-VMReplicationStatistics -VM $vm` | `not_replicated` |

**Console (WP-V), wave 2: native agent code, `Quick`**

| Action | W | Tier | Perm | T | Wait | Drops | Runs | Own refusals |
|---|---|---|---|---|---|---|---|---|
| `vm_screen` | 2 | 0, Sensitive (rd), Keep 5m, not stored | rd | 20 | 15s | | agent Go (go-ole WMI, like `agent/escrow/reader_windows.go`): `Msvm_VideoHead` resolution, `GetVirtualSystemThumbnailImage(TargetSystem = realized settings, W, H)` at the guest's aspect, ≤ 800 px wide; RGB 565 → PNG with Go's `image/png`, ≤ 56,000 base64 characters (else smaller) | `vm_not_running`, `shielded_vm` |
| `vm_keys` | 2 | 1, `OneAtATime hyperv_keys` | rd | 20 | 15s | | agent Go: `Msvm_Keyboard` `TypeCtrlAltDel`, `TypeKey` (fixed key enum), `PressKey`/`ReleaseKey` (fixed chord enum), `TypeText` (Secret, printable ASCII ≤ 256, US layout as Hyper-V maps it) | `vm_not_running`, `shielded_vm`, `not_ascii` |

Total: 7 foundation, 9 lifecycle, 1 create, 4 ISO, 9 settings, 5 checkpoints, 13 storage, 7 networking, 4 external,
5 transfer, 3 host, 4 replication, 2 console = **73 actions**.

#### 5. Rules per area

##### 5.1 Shared script rules (`hvlib`)
* Head as `activedirectory/src/head.txt`, then `hvlib/src/lib.txt` (frozen after the walking skeleton, §2), then the
  area's `src/lib.txt` if any, then the body. `gen.sh` prefixes helper variables `fn_` as AD's does.
* `Import-HyperV` is first in every body except `status` and `tools_install`. It refuses `os_unsupported`,
  `module_missing` and `hyperv_not_running`, in that order.
* **Address by ID (B1).**
  * `Get-TargetVm` (`-Id`), `Get-TargetSwitch` (`-Id`), `Get-TargetCheckpoint` (`-Id`), `Get-TargetAdapter` and
    `Get-TargetIntegration` (`-eq` on ID or ID suffix among the VM's objects) each assert exactly one match.
  * Objects are piped to the next cmdlet.
  * No Hyper-V cmdlet ever gets `-Name`, `-VMName`, `-SwitchName` or `-SnapshotName` from a parameter, except the
    creating cmdlets (`New-VM -Name`, `New-VMSwitch -Name`, `Rename-*` `-NewName`, the snapshot name of a new
    checkpoint).
  * Filters use `.StartsWith(…, [StringComparison]::OrdinalIgnoreCase)`, never `-like`.
  * Files use `-LiteralPath`.
  * A Go test (`TestNoNameLookups`) scans every body for the forbidden pairs.
  * New names (VM, switch, checkpoint) refuse `* ? [ ] `` \ / : " < > |`, control characters and leading or trailing
    spaces in the server's `Check`.
* **Enums, never text (M8).**
  * States, heartbeat, replication health and operational status are read as enums (`[int]` or `.ToString()` of the
    enum).
  * `Stop-ForHyperVError` maps:
    * by exception type and `FullyQualifiedErrorId`'s error-ID part;
    * by CIM return codes: 32768 failed, 32769 access denied, 32770 not supported, 32773 invalid parameter, 32774 in
      use, 32775 invalid state, 32778 out of memory, 32779 file not found.
  * `.Message` is only copied as display text. A Go test forbids `.Message -match`, `-like` or `-eq` in bodies.
* Every change refuses clustered (`IsClustered`) and shielded VMs in the script, and also on the server (`Guard` on the
  `inventory` snapshot: 409 before a job exists).
* Shared helpers: `Get-DiskUse` (§5.5), `Test-HostPath` (§5.8), `Test-SpaceReserve` (§5.7), `Limit-Page`,
  `ConvertTo-VmRow`, `ConvertTo-AuditText` (compact JSON, ≤ 3,900 characters), `Start-VmmsJob`/`Get-JobResult`
  (CIM return 0 or 4096 → job ID), `Wait-VmState` (≤ 60 s).

##### 5.2 Lifecycle
* States come from the `VMState` enum: running, off, saved, paused, starting, stopping, saving, pausing, resuming,
  resetting, and `*_critical` (Critical states, meaning storage is unreachable).
* Graceful shut down and restart call `Msvm_ShutdownComponent` only after checking that service. If the guest does
  not finish within 120 s, the result says `stopping` and Tasks shows the end. Nothing ever escalates to turn off.
* Bulk selection offers tier 1 only, one request per VM, each audited.
* A VM whose Notes still carry `EasyRMM:creating:` shows "Incomplete: creation was interrupted" with Delete offered.

##### 5.3 What changes while the VM runs

The console disables fields that need the VM off ("Turn the VM off to change this"). The script still tries, and
Hyper-V's invalid-state answer becomes `vm_must_be_off`. Sources: Microsoft's "What's new in Hyper-V on Windows Server
2016" (adapter hot add for Gen 2; runtime memory resize for 2016 and Windows 10 guests). Each row is proven in P-W1x.

| Setting | While running |
|---|---|
| Name, notes, automatic start action and delay, checkpoint type, automatic checkpoints | yes |
| Automatic stop action, smart paging and checkpoint locations | off only |
| Processor count, migration compatibility, nested virtualization | off only |
| Processor reserve, limit, weight | yes |
| Dynamic memory on or off | off only |
| Static startup memory | yes on supported guests, else off |
| Dynamic minimum (lower only), maximum (higher only), buffer, weight | yes |
| SCSI disk attach and detach (not the boot disk), DVD media | yes |
| IDE disk or DVD attach and detach (Gen 1) | off only |
| Adapter add and remove | Gen 2 yes, Gen 1 off only |
| Switch connection, VLAN, MAC spoofing, DHCP and router guard | yes |
| Static MAC | off only |
| Secure Boot, template, boot order, vTPM, configuration version | off only |
| Integration services, metering | yes |

##### 5.4 Switches and the cut-off risk (B2, M1, M2)

**Host-used adapters.** `switch_list` marks a physical adapter `hostUsed` with reasons when any of these is true:
* It, or a vEthernet adapter on an external switch bound to it, has a non-link-local IP address.
* It carries a default route.
* It is the adapter `Find-NetRoute` picks for the console's `serverHost`.
* It carries iSCSI sessions (`Get-IscsiSession` initiator addresses) or SMB client connections
  (`Get-SmbMultichannelConnection`).
* It is an LBFO team member or a team, or a SET member (`Get-NetLbfoTeamMember`, `Get-VMSwitchTeam`).

Team members are refused (`team_member`). Adapters with a VLAN ID set in the driver are refused
(`adapter_vlan_tagged`).

**Which changes are guarded.**
* Wave 1 offers no change that binds, unbinds or reshares a host-used adapter.
* Wave 2's three external actions are tier 3 with step-up. When the adapter they touch (before or after) is host-used,
  they run behind a revert.

**The revert (ADR-0090's rule plus a reachability check, decided in review):**
1. **The ID comes first.** The console (or API caller) makes `revertId`, a GUID, and sends it with the request. It
   is known before any result arrives. `switch_list` shows any pending revert, with its ID, switch, change and
   deadline, from the host's registry, so any operator with `hyperv.manage` can keep it, even when the change's own
   result never arrives.
2. **Window.** 10 minutes by default; the operator may pick 5 to 30. Parameters `probeHost` and `probePort`, filled
   by the console with its own address, are used at the deadline (step 6). A caller who can make the change can also
   keep it, so letting the caller choose the probe gives nothing away.
3. **Saved state, before anything changes.** Written to
   `HKLM:\SOFTWARE\EasyRMM\HyperV\Revert\<revertId>` as JSON:
   * the switch's ID, name, type, bound adapter (interface GUID) and AllowManagementOS;
   * its management-OS vNICs (name, MAC, VLAN);
   * the full IP configuration of the physical adapter and of each vEthernet involved: DHCP on/off, IPv4 and IPv6
     addresses with prefixes, default routes with metrics, DNS servers, interface metrics;
   * the VM adapters connected to the switch.
4. **The revert script** is its own file, `network/revert/revert-switch.ps1`. It is AST-checked, and its SHA-256 is
   pinned in a Go test. `gen.sh` embeds it in the arming scripts as a literal here-string, and a test checks that it
   is copied verbatim.
   * The arming script writes it to `C:\ProgramData\EasyRMM\HyperV\revert-switch.ps1`. The folder is created with
     the protected DACL `D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)` in one call (`[IO.Directory]::CreateDirectory(path,
     DirectorySecurity)`, as `agent/host/system_windows.go` `Protect` creates folders).
   * If the folder already exists and is not owned by SYSTEM or Administrators with that DACL, the change is refused
     with `revert_unavailable`. A stranger's folder is never reused.
   * The file is read back and its hash compared.
   * No `-EncodedCommand`: that would slip through a gap in the AST rule instead of being checked by it.
5. **The task.** `EasyRMM Hyper-V revert <revertId>` runs as SYSTEM with two triggers: at the deadline with
   `StartWhenAvailable`, and at start-up. Its action is `powershell.exe -NoProfile -NonInteractive -ExecutionPolicy
   Bypass -File <path> -RevertId <id>`.
   * **Dry run before the change.** The task is started once in probe mode, and the script records `probedAt` in the
     registry. If that does not appear within 30 s, the task and files are removed and the change is refused with
     `revert_unavailable`. This catches Task Scheduler, a machine-policy ExecutionPolicy, AppLocker and WDAC.
6. **At the deadline** (or at start-up past the deadline), if the record is not kept:
   * The task first tries TCP to `probeHost:probePort` three times over 30 s.
   * If that connects, it keeps the change and records "kept: EasyRMM was reachable". The agent's own reconnection
     backs off up to 5 minutes (`agent/channel/channel.go`), so a reachable host can still look silent at the
     deadline. This check stops the revert firing every time on such hosts.
   * Otherwise it restores the saved state:
     * re-create, re-type, rebind or re-share the switch;
     * re-apply the saved IP configuration to the adapter or vEthernet;
     * reconnect the VM adapters.
   * It then checks the adapter's bindings and records `reverted` or `revert_failed` with what it could not do.
7. **Keep.** `switch_keep` reaching the host and returning is the proof that the host is still reachable
   (ADR-0090's reasoning). The console banner counts down and offers **Keep the change**.
8. One revert at a time per host (`revert_pending`). Records older than 7 days are cleared by the next arming script.

##### 5.5 Disk use (B3): one helper, every chain

`Get-DiskUse` (hvlib) builds a set of every file that:
* any VM's hard disk drives or any checkpoint's hard disk drives use, following each disk's `ParentPath` to the root
  (`Get-VHD` per chain link, cached per path);
* any VM's or checkpoint's DVD drive holds;
* a folder scan finds as a parent: the host's default VHD path, each VM's configuration and checkpoint folders, and the
  target file's folder, 2,000 files at most. Unattached differencing disks there name their parents.

Each entry says who uses it (VM, checkpoint, child disk).
* `vhd_delete`, `vhd_merge`, `vhd_shrink` and `vhd_compact` refuse any file in the set.
* `vm_delete deleteFiles` deletes only the VM's private chain files.
* The dialog says honestly that an unattached child disk outside the scanned folders is not found.

##### 5.6 Long work: VMMS jobs, BITS, and the create wizard
* Long operations follow §3. Tasks is the one place to follow them, and each started operation also shows a toast that
  links to it.
* **Create with a fixed or copied disk.** The wizard first sends `vhd_create` (fixed) or `vhd_copy` (template), follows
  the job in Tasks, then sends `vm_create` with that disk as "existing". If the person leaves, the disk is kept, and
  the Virtual disks section lists it as unused.
* **ISO download (wave 2)** is a SYSTEM BITS job, which survives agent restarts, updates and reboots.
  `iso_download_finish` hashes and renames the file.
  * Before starting, the script refuses if the host name resolves to loopback, link-local, multicast or unspecified
    addresses. The server's `Check` applies `netguard`'s rules to IP literals.
  * Private addresses are allowed: internal mirrors are normal, and nothing from the download returns to the caller
    except the hash verdict.
  * TLS 1.2 or later is enforced.

##### 5.7 Free-space reserve (M11)
* A change that writes to a volume is refused with `insufficient_space` if free space afterwards would fall below the
  larger of 10% and 20 GiB. This covers fixed create, copy, convert to fixed, export, storage move and ISO download.
* `checkpoint_create` and new dynamic disks warn instead: `lowSpace`, or "the volume's dynamic disks could grow past its
  free space".
* The reason: Hyper-V pauses every VM on a full volume (Paused-Critical).

##### 5.8 Paths
`Test-HostPath` requires all of these:
* a fixed volume;
* none of these folders, unless the path is in Hyper-V's own `C:\ProgramData\Microsoft\Windows\Hyper-V` subtree:
  Windows, Program Files, `ProgramData\Microsoft`, any EasyRMM folder;
* no 8.3 short-name segment (`~` followed by a digit);
* no reparse point on any existing segment.

PowerShell 5.1 has no final-path call without `Add-Type`, so short names and links are refused rather than resolved.

##### 5.9 Clusters and shielded VMs
* `status` names the cluster.
* Changes to clustered VMs are refused (Guard + script).
* Switch rename, removal and external changes, and `service_restart`, are refused on a cluster node (`clustered_host`).
* Shielded VMs refuse every change and the console.

#### 6. Console

| Option | Verdict |
|---|---|
| Screen picture via `GetVirtualSystemThumbnailImage` (raw RGB 565 at a requested size; `TargetSystem` is the VM's realized `Msvm_VirtualSystemSettingData`) | **W2**, native agent action, PNG made in Go (no GDI+ in a service) |
| Keyboard via `Msvm_Keyboard` | **W2**, native; one key or line per job; `OneAtATime hyperv_keys`; the browser sends the next only after the previous result, so order is kept; 15 s expiry, so a late key never lands on a later screen |
| Mouse via `Msvm_SyntheticMouse` | later |
| Host's desktop through MeshCentral (Hyper-V Manager, VMConnect) | **W1**, a button; not on Server Core, which the panel says |
| Guest's own device (when linked) | **W2**, a link |
| VMConnect (RDP to 2179 with a pre-connection PDU carrying the VM's ID; Guacamole's `security=vmconnect`) | later, after a spike: can MeshCentral's relay send the PDU; else IronRDP WASM or guacd as a new component (owner decides) |

**Refresh and audit.**
* The picture refreshes every 10 s while the panel is visible and focused, and every 2 s for 20 s after a key.
* It pauses after 2 minutes without a key ("Paused: click the picture to continue"). There is no Refresh button,
  following the "no Read-now" rule.
* Each frame and key is a job with **two** audit rows (`winmod.<action>` and `.result`, `jobs/winmod.go:400-403`).
  Ten minutes of active use is about 150 rows. The ADR says so.
* Whether one "console session" row may replace them is an ADR-0073 amendment for the owner (Q-O1).

#### 7. Linking a guest VM to its device (wave 2)

**Signals.**
* The VM's BIOS serial (realized settings) against the guest device's `device_inventory.data->'system'->>'serial'`.
* VM adapter MACs (normalised to upper-case without separators) against the device's interface MACs.
* `BIOSGUID` against an asset's `smbios_uuid` where filled.

**Always proposed, never linked automatically (ADR-0066's rule).**
* A candidate in the same organization makes a proposal on the VM's summary and on the guest's Overview, with its
  evidence (serial, MACs).
* The operator chooses **Link**, picks among several candidates, or chooses **Not this device**. That answer is kept,
  so the same proposal is not made again.
* ADR-0066's own `asset_link_proposals` is not built at rc.18 (no migration holds it), so the interaction is
  built here, kept visually and verbally the same as ADR-0066 describes it.

**Storage.**
* Table `hyperv_guests`, kept by a `jobs.Service.OnWinmodResult` hook (inside the result's transaction,
  `jobs/winmod.go:77`) on `inventory` and `vm_list` results. Both carry the serial and MACs.
* `seen_at` is rewritten only when it is older than an hour. Rows unseen for 7 days are purged.

**Shown:**
* the VM summary ("EasyRMM device: WEB-01");
* a list icon;
* the guest Overview ("Virtual machine 'web01' on HV-01");
* an organization and site **Virtual machines** tab.

Each appears only if the viewer may see the other device.

#### 8. Events and alerts

* **Channels.** `Microsoft-Windows-Hyper-V-VMMS-Admin` and `Microsoft-Windows-Hyper-V-Worker-Admin` are added as
  optional channels with source `windows.hyperv`. The names are confirmed on the test host (S-step).
* **Preset** "Hyper-V virtual machine problems": those channels; critical, error and warning; 7 days.
* **Log detection `hyperv_vm_crashed`** (Sticky, warning, **off by default**) on Worker-Admin 18560 (VM reset after a
  triple fault) and 18590 (guest fatal error). It is switched on by default only in the release after P-W proves it.
* **Module alert kinds** (`health`, `status`):

| Kind | From | Default | Severity | On |
|---|---|---|---|---|
| `hyperv_service_stopped` | `status`, `rolekit.ServiceStoppedKind` | 10 min grace | critical | yes |
| `hyperv_vm_critical` | a VM in a Critical state | – | critical | yes |
| `hyperv_heartbeat_lost` | a running VM with heartbeat enum LostCommunication (not NoContact) | 60 min grace | warning | yes |
| `hyperv_checkpoint_old` | oldest checkpoint of any type but Replica types, days 1–365 | 7 days | warning | yes |
| `hyperv_replication_unhealthy` | replication health enum Critical; not applicable without replication | – | critical | yes |
| `hyperv_autostart_vm_off` | a VM set to start automatically is off | 60 min grace | warning | no |

* Host CPU, memory and disk use the built-in kinds.
* Alert text names only the VM.

#### 9. UI

**Device tab "Hyper-V".**
* It is registered in `DEVICE_MODULE_TABS` and gets an icon line in `SECTION_ICONS` (`DeviceDetailPage.tsx:92`).
  `?tab=hyperv`.
* The `ModuleTab` frame shows the name, as-of time, refreshing, offline and unavailable states.
* Sections are chosen with **`Segmented`** (as `roles/RolesTab.tsx`): Overview · Virtual machines · Switches · Disks ·
  Tasks · Events. The device page's own side navigation stays the only vertical one.

**Overview.**
* `StatTile`s, `UsageMeter` for volumes, and a `KeyValueList` of host facts.
* Settings (`host_set`) and Restart Hyper-V service.
* `Alert`s:
  * tools missing, with **Install Hyper-V PowerShell tools**;
  * hypervisor not running, meaning the BIOS setting or `hypervisorlaunchtype`, plus a restart;
  * OS unsupported;
  * cluster node;
  * inventory truncated.

**Virtual machines.**
* `Toolbar`: search (debounced), state filter, **New VM**, **Import**.
* `TableWrap` table with **Load more**.
* Right-click on a row and its "…" button open the same `RowMenu` (`web/src/nav/RowMenu.tsx`).
* Bulk start, save, pause and resume.

**VM detail** (`&vm=<id>&view=<section>`, back link).
* The header actions come from the same `vmActions(vm, can)` as the row menu.
* `Segmented`: Summary · Screen · Settings · Checkpoints · Replication.
* The Settings cards say which fields need the VM off. The Disks card uses `diskActions()` and the Network card uses
  `nicActions()`: the same functions the host's Disks and Switches sections use.

**Shared dialogs.**
* `roles/kit.tsx` is generalised to take a `subject` (today it binds `device.name`: `kit.tsx:14-24`). Hyper-V uses it
  with the VM's, switch's, disk's or computer's name.
* A step-up is the API client's existing handling of 401 `step_up_required`.

**Refusal text.** Each area has a `refusals.ts` (code → plain sentence and next step), and the index joins them. A Go
test checks that every `Stop-With '<code>'` in every body has a text.

**Empty states.** "No virtual machines on this host yet. New VM" and the same pattern for switches, disks,
checkpoints and Tasks.

**Offline.** Reads show the stored data with "as of". Tier 2 and 3 actions and the console are disabled with "This
computer is offline".

No "Read now" buttons anywhere.

**Guest device Overview:** one row (W2). **Organization and site:** a "Virtual machines" tab (W2).

#### 10. Data shapes (JSON results; Go types in each package)
* `VMRow`: `id, name, state, generation, version, cpuCount, cpuUsage, memoryAssigned, memoryDemand, memoryStartup,
  dynamicMemory, uptimeSeconds, heartbeat, replicationHealth, clustered, incomplete, busy, biosSerial, macs[]`.
* `vm_list`: `{items: VMRow[], next, total}`.
* `status`: `{serviceState, tools, supported, osBuild, hypervisorPresent, serverCore,
  cluster{node,name}, host{logicalProcessors, memoryBytes, memoryFreeBytes, vmPath, vhdPath, numaSpanning,
  enhancedSession, defaultVersion, migration{…}}, replicaServer, counts{…}, volumes[{path, freeBytes, sizeBytes}]}`.
* `inventory`: `{total, truncated, vms[{id, name, state, clustered, serial, guid, macs[]}]}`.
* `tasks`: `{items[{id, type, vmId, vmName, percent, state, started, errorCode, message}]}`.
* `switch_list`: `{switches[…], adapters[{id, name, description, hostUsed, reasons[], team, vlanTagged, boundTo}],
  pendingRevert{id, switch, change, deadline, probeHost} | null}`.
* Change results: `{done, jobId?, row?, old, new}` (`old` and `new` as text).
* `hyperv_guests`: `host_device_id, vm_id (PK pair), organization_id (RLS), vm_name, state, bios_serial, bios_guid,
  macs text[], clustered, guest_device_id, link_state (none|proposed|linked|refused), candidates uuid[],
  decided_by, decided_at, seen_at`.

#### 11. Security
* Fixed, pinned actions only. Parameters arrive on stdin. AST check. No `$env:` reads in catalogue scripts.
* Local host only (no `-ComputerName`, `-CimSession`, `-DestinationHost`).
* Address by ID; no wildcard names; `-LiteralPath`; paths as §5.8; deletion only of .vhd, .vhdx and .iso outside every
  chain.
* Typed confirmation of the object's name; step-up for tier 3; every action audited, with old values as text.
* Keyboard text is a Secret (sealed, delivered once, never stored or audited). Screen results are Sensitive and kept
  5 minutes.
* The revert script is pinned, AST-checked and written into a protected folder; its task is dry-run first.
* ISO download as §5.6, Site Admin only.
* Clustered and shielded VMs refused (Guard + script).
* Organization scope through the module gate and devscope; guest links never cross organizations.

#### 12. Tests
Each package tests its own part: table tests of the catalogue, PowerShell cases on Windows CI, and a proof on the real host before a release.

#### 13. Out of scope, or later
* **v2:** live migration, Replica enable, failover and reverse, cross-host storage moves (second host; ADR-0076
  amendment).
* **Later:**
  * full console (spike), mouse, push of state changes;
  * Windows 10/11, cluster operations;
  * SET teams, VLAN trunks;
  * import that copies, UNC export and import;
  * chargeback reports;
  * Defender's Hyper-V exclusions (through the Defender module);
  * `Copy-VMFile`, PowerShell Direct.
* **Out:**
  * installing or removing the role;
  * SCVMM, HGS and shielding;
  * GPU partitioning and DDA, SR-IOV and QoS policies, SDN;
  * Hyper-V containers, VHD Sets, pass-through disks;
  * VM backup (its own ADR).

#### Consequences
* 73 more actions, two of them native, so agent releases carry Hyper-V code.
* Three framework fields that other modules may adopt.
* The audit grows with console use, by two rows per frame.
* Windows CI installs Hyper-V's PowerShell tools.

## Amended 2026-12-05 (decided in review): host runner pieces generalised

[ADR-0101](0101-firewall-library-editing-and-inbound-policy.md) moves the registry, mutex, folder, file and task helpers of the Hyper-V host runner into a shared `winmod/hostrun` library, each taking a root name (`HyperV`, `Change`, `CA`). Hyper-V's behaviour, paths, names and SDDL do not change; its scripts are regenerated with new pins. Status: proposed, being built.

## Amended 2026-12-13: wave 1 as built

Each wave 1 work package adds one dated paragraph under its own heading, and only for what differs from the draft above (what it built, what it refused to build, a new refusal code or operation kind). A package that thinks it needs a new decision stops and asks the integrator for an ADR number. The prep commit (P0) also changed, for every package: an operation's space reservation is keyed by the lower-case drive letter of the path, not by a volume GUID ([the contract](../../notes/hyperv-safety-contract.md), sections 4 and 7.11); `vm_delete` now receives the registered VM IDs; `Start-HvOperation` is the one start body of every operation action.

### WP-C: create virtual machine

`hyperv.vm_create` is built as written (tier 1, `hyperv.manage`, timeout 600, wait 5 minutes, operation kind `create`, the runner sequence `disk`, `promote`, `vm`, `clear_marker`, `start`). What differs from the draft:

- **Flat parameters in whole units.** A parameter is a 32-bit number and never an object, so the plan's `memory` object is `memoryDynamic`, `memoryStartupMB`, `memoryMinMB`, `memoryMaxMB` and the disk size is `diskSizeGB`. The script turns them into bytes.
- **The answer is the start result** (`opId`, `state`, `epoch`, `alreadyStarted`). The machine does not exist yet, so the result row carries `opId` and `state`, not a `vmId`; the operation's record in Tasks names the machine once it is made.
- **Reserve** covers a new fixed disk only. The size of a copied disk is not known to the server; the script reads it and checks the space itself (minus what other operations reserved).
- **A copy is a storage-service job** (`ConvertVirtualHardDisk`, the disk's type kept; a differencing source becomes dynamic) written to the staging folder like a fixed disk. A new dynamic disk and a differencing disk are made in the `vm` step, in one quick call, and journaled first.
- **A `vm` step is whole when the notes say so.** The machine is marked `EasyRMM:creating:<opId>` right after `New-VM`, configured (every setting is applied idempotently, so Resume re-applies them), and then marked `...:ready`; `clear_marker` removes the mark. There is a short window between `New-VM` and the marker; a machine left in it is found by name on the next try (`exists`).
- **Refusal codes.** The pre-journal refusals are `exists`, `path_refused`, `insufficient_space`, `insufficient_memory`, `switch_missing`, `iso_missing`, `parent_missing`, `vhd_busy` (the contract's name, not `vhd_in_use`), `not_found` (an existing or source disk) and `not_supported`; all settle the record not started. New texts in the console's table: `vhd_busy`, `switch_missing`, `iso_missing`, `parent_missing`.
- **No new operation kind, permission, migration or ADR number.** `Invalidates` is `vm_list`, `vm_get`, `tasks`; the disk and switch lists join with their packages.

### WP-SET: VM settings, integration services and metering

2026-12-12. What differs from the draft: memory is counted in MiB on the wire (`startupMb`, `minimumMb`, `maximumMb`), because the framework's whole numbers are 32 bits and a byte count of a large host does not fit. Each action changes only the fields the request names, and a request that names none is refused (422). `vm_set_firmware` takes `secureBoot`, `template` (a Secure Boot template as Hyper-V names it) and `bootOrder`, a list of positions of the current order ("1,0,2"): the boot entries are devices and have no stable name, so the console sends the order it saw, and the script refuses a list that is not a permutation of the current entries. `vm_integration_set` takes `serviceId` (the GUID at the end of the service's `Id`) and `enabled`. `vm_metering_set` takes `mode` (`enable`, `disable`, `reset`). The two location settings of `vm_set_general` (`-SnapshotFileLocation`, `-SmartPagingFilePath`) are not built (path-writing, off only; later). `vm_tpm_enable`, `vm_tpm_disable` and `vm_upgrade_version` assert the VM is off in the script (a TPM needs a key protector made first, and a version upgrade cannot be undone), so a running VM is refused before any change; the other actions are tried and Hyper-V's invalid-state code (32775) becomes `vm_must_be_off`. New refusal codes: `memory_rule`, `vm_incomplete` (a VM whose creation was interrupted), `already_latest`, `has_checkpoints` (Hyper-V does not upgrade a VM that has checkpoints), `metering_off` (reset needs metering on). No migration, no job kind, no operation kind and no new permission.

### WP-CK: checkpoints

2026-12-13. Five actions, as the catalogue says. What differs from the draft:

* **Create and delete are runner operations of kind `job`; apply is kind `apply`** (contract 6.6). `checkpoint_create` has two steps, `job` (a VMMS `CreateSnapshot` of type 2, so Hyper-V uses the VM's own checkpoint type) and `name`, which gives the optional name to the one checkpoint this operation made (found by the IDs recorded before the job). A name cannot be passed to `CreateSnapshot`, so the second step exists; when two checkpoints appear at once the name is left as Hyper-V made it. The brief's kind `job` has one step; a package may list more steps for a kind.
* **Delete** uses `DestroySnapshot` or, with `subtree`, `DestroySnapshotTree` (CIM, by the checkpoint's settings object). The disk merge that follows is Hyper-V's and is never canceled (`merge_job` in `job_cancel`).
* **Apply** is `checkpoint` (save current, A, `end`, rollback `apply_saved`), `turn_off`, `apply`. The saved-current checkpoint is found by the IDs recorded before step one and journaled as an output. Roll back applies it and never deletes a checkpoint.
* **New refusal codes:** `checkpoints_disabled`, `checkpoint_renamed`, `replica_checkpoint`. They are given before the journal write, but are not in the server's `notStartedCodes` (`server/internal/hyperv/apply.go`), so such a record is settled by the journal read ("sent") rather than `not_started`. The integrator may add them to that list.
* **Subject** of apply and delete is the checkpoint's current name (`checkpointName`), not the VM's. The script refuses `checkpoint_renamed` when it changed.
* `checkpoint_create` takes an optional `name` (a new name: no colon or slash), default chosen by the console: `EasyRMM 2026-12-12 10-30`. Its result carries `lowSpace`.
* No migration, no new permission, no new operation kind, no lib change.

### WP-ST: virtual disks and a VM's drives

Built as the 13 actions of the catalogue, in `winmod/hyperv/storage`. Departures from the draft, all small:

* **Sizes are whole mebibytes** (`sizeMiB`, 3 to 67,108,864). The framework's whole numbers stop at 2^31, which is under a terabyte in bytes, so a byte count cannot carry a disk size.
* **Reserve**: a fixed `vhd_create` reserves its size, and `vhd_copy` and `vhd_convert` reserve the request's `sizeMiB` (the console sends the source file size, or the whole size for a convert to fixed; the script refuses `size_changed` when the disk needs more). All through `hvlib.ReserveOn`.
* **Operation kinds**: `write` (create, copy, convert: a staged VMMS job, then a promote) and `job` (compact, expand, shrink, merge: one job in place), as the contract's 6.6 lists them. No new kind. `vhd_delete` and the three drive actions are not operations: they finish inside the call.
* **New refusal codes**: `file_type`, `vhd_busy`, `vhd_in_use`, `vhd_is_parent`, `checkpoint_chain`, `parent_missing`, `vhd_differencing` (a differencing disk is converted, not copied), `not_dynamic`, `not_differencing`, `not_larger`, `not_smaller`, `below_minimum`, `no_free_slot`, `boot_disk`, `iso_missing`. `vhd_busy` is checked from the open journal entries before the journal write.
* **Merge** merges a differencing disk into its immediate parent only, and refuses unless no other disk, VM, checkpoint or DVD drive reaches either file. `.avhdx` files are listed and read, never deleted, merged or attached.
* **Online expand** works for a `.vhdx` on a SCSI controller of a running VM (proved on a real Hyper-V host in CI, through `ResizeVirtualHardDisk`). **Shrink** needs a disk with a partition: Hyper-V gives a disk with none no minimum size, so it is refused as `below_minimum` before anything starts. A **merge** deletes the child file when it ends (seen on the same host).

### WP-N: virtual switches and a VM's adapters

Built 2026-12-12: the seven actions of the table, as single calls (no operation, no runner, no `opId`). What differs from the draft:

* **No external switch of any kind.** `switch_list` has no `serverHost`, `hostUsed`, reasons or pending revert; `switch_create` makes Internal and Private only; `switch_set` refuses **any** change of an External switch (not only a type change) with `external_type_change`; `switch_remove` refuses an External switch with the new code `external_switch`. The guard against cutting the host off is therefore structural in wave 1. WP-X adds `hostUsed`, the external actions, the revert and `switch_keep` together, and then lifts these two refusals.
* **New refusal codes:** `switch_renamed` (the typed switch name is not the switch's name any more, as `vm_renamed` is for a VM), `switch_missing` (the switch an adapter is to be connected to is gone), `external_switch`, `clustered_host`, `switch_in_use`, `external_type_change`. The messages of `switch_in_use` and `clustered_host` carry no count: a script's text is a constant (the AST rule on strings built from a parameter), and the console shows the VM count from the list.
* **A cluster node** is a host whose Cluster service (`ClusSvc`) runs. `switch_create` there returns `clusterNode: true` (the console reminds the operator to make the same name on every node); rename and remove refuse `clustered_host`. This is looser than `status`' own check (which also reads `HKLM:\Cluster`) so that a stand-in can drive it; a host with the service running and no cluster registry key does not exist in practice.
* **Results.** A switch change returns `{done, switch, old, new}` (`switch` absent after a removal; `clusterNode` on a create); an adapter change returns the VM's row and `{adapter}` with `hvlib.Changed`'s `old` and `new`. `old` and `new` are the compact JSON of the switch's name, kind and notes, or of the adapter's row, and are the two audit fields of the `.result` row.
* **Adapter rules.** `vm_nic_add` and `vm_nic_remove`: Generation 2 while off or running, Generation 1 only while off (`vm_must_be_off`), and paused, saved or busy states are refused (`vm_state`, `vm_busy`). `vm_nic_set` takes off or running; a MAC change (static or dynamic, when it differs from the current one) needs the VM off. A connection Hyper-V refuses after `Add-VMNetworkAdapter` removes the adapter it just added, so a failed add leaves the VM as it was. Everything a `vm_nic_set` asks is checked before its first change.
* **The adapter's guards** (MAC spoofing, DHCP guard, router guard) are not in `vm_get`'s adapter rows (the foundation's, which WP-N does not own), so the change dialog shows them as "Leave as it is / On / Off"; the result row carries their values after the change.
* `vm_delete`'s drops are unchanged: it does not add `hyperv.switch_list`, because `lifecycle` is not WP-N's.

### WP-T: export, import and storage move

As built, where it differs from the draft above (all of it proved on a hosted Windows Server 2025 runner with real Hyper-V):

* **Sizes** travel as `sizeMb` (mebibytes): a numeric parameter is at most 2^31-1, so a byte count of a real VM would not fit.
* **Export** is `ExportSystemDefinition` with `CopySnapshotConfiguration` 1 (the VM as it is; checkpoints are not exported) into `<folder>\.easyrmm-partial-<opId8>\a<attempt>\`, promoted by one directory move to `<folder>\<VM name>`. A running or paused VM uses `CaptureLiveState` 1 and keeps running: 0 fails on a running VM and 2 asks the guest for an application-consistent copy, which a guest with no integration services refuses. A checkpoint export is `CopySnapshotConfiguration` 2 with `SnapshotVirtualSystem` set to the relative reference `Msvm_VirtualSystemSettingData.InstanceID="Microsoft:<id>"` (the bare InstanceID is refused).
* **A configuration keeps the old absolute paths of its disks**, so an export cannot be imported in place as it stands. The `check_disks` step takes each disk from the import folder (`Virtual Hard Disks`, or the one file of that name under the folder) and repoints the planned VM with `ModifyResourceSettings`; a disk with no copy in the folder, another VM's disk, a non-disk file and a physical disk refuse the import (`import_disk_outside`, the planned VM destroyed). A DVD or floppy image outside the folder is detached. `import_disk_outside` is therefore a runner refusal and not a pre-journal one.
* **`import_check`** is an inline operation of kind `check` (the script writes its three steps itself, as `vm_delete` does); the planned VM is journalled before it exists when its ID is the configuration file's name, and after it exists when a new ID was needed (the ID is then unknown). It answers the disks, the adapters (`switchMissing`) and Hyper-V's problems with their own message numbers (`33012` switch, `40010` disk); the console turns known numbers into sentences and shows unknown ones with the number.
* **The planned VM is given the import folder** for its configuration, checkpoints and paging file (`ModifySystemSettings`:
  `ConfigurationDataRoot`, `SnapshotDataRoot`, `SwapFileDataRoot`), in the `realize` step, just before `RealizePlannedSystem`.
  Without it `ImportSystemDefinition` leaves the configuration in the computer's default folder and the source computer's
  paths for the other two, which `Import-VM -Register` does not do (lab, 2026-12-27). An import stopped before that step
  writes nothing into the folder.
* **`newId`** works in place (`GenerateNewSystemIdentifier`) while the source still exists: P-T3 is proved, and the mode stays. An adapter left disconnected realizes.
* **`vm_move_storage`** is `MigrateVirtualSystemToHost` with the default `Microsoft:Storage` migration setting (`MigrationType` 32769), **no `DestinationHost`** (any value, including the host's name, is refused with 32773), `NewSystemSettingData` with the four data roots set to the new folder and `NewResourceSettingData` with each VHD's new path. A running VM keeps running (P-T4 proved). The old folder keeps an empty `Virtual Machines` folder: both folders are leftover candidates.
* **New refusal codes:** `staging_path`, `import_disk_outside`, `import_incompatible`, `import_changed`, `version_unsupported`, `same_folder`. `same_folder` (and `exists` for a folder that is not empty) are refused before the journal write, so the server's `notStartedCodes` needs `same_folder`.
* **Known limit, an hvlib matter:** `Get-FileVerdict` refuses to delete a `.vmcx`, `.vmrs` or `.vmgs` whose name is a registered VM's ID, and the staged files of an export of an existing VM are named so. Roll back and Leftovers can delete the staged disks but not those three files while the source VM is registered.

### WP-H: host settings, service restart, health and alerts

Built 2026-12-12 as `feat/hyperv-host`. The three actions are `host_set`, `service_restart` and `health`; the six alert kinds are `hyperv_service_stopped`, `hyperv_vm_critical`, `hyperv_heartbeat_lost`, `hyperv_checkpoint_old`, `hyperv_replication_unhealthy` and `hyperv_autostart_vm_off`. Differences from the draft:

* `health` imports the Hyper-V module first like every read but `status`, so with the service stopped it refuses `hyperv_not_running` and stores nothing; the stopped service is the `status` read's alert. The VM alerts then judge a reading that is stale, which is unknown and changes nothing.
* The checkpoint alert's threshold is 1 to 100 days, not 1 to 365: the monitoring registry bounds every module threshold at 100 (`RegisterModuleAlerts`). The health carries the 20 oldest checkpoints (the oldest of each type of each VM, replica types left out) with the age the host read, so a threshold's offenders are a prefix of the list.
* `service_restart` is not an operation in wave 1 (no journal entry of its own): it refuses `jobs_running` while any VMMS job is active, any journal entry is open or any host hold is live, and `clustered_host` on a cluster node. New refusal codes: `jobs_running`, `clustered_host`.
* `host_set` does not set enhanced session mode (rc.40's `host_enhanced_session` does). It takes the computer's name (`device`) as its typed subject and returns `restartNeeded` when the NUMA spanning value changes. It checks every path (`Assert-HostPath`, the folder must exist) before the first `Set-VMHost`.

## Amended 2026-12-22: wave 3 is designed in ADR-0115

[ADR-0115](0115-hyper-v-wave-3-moves-clusters-and-the-vtpm-guardian.md) (proposed, not built) decides the section 13
items of waves 2 and 3 that wave 2 did not take: live migration between standalone hosts, moves of a VM's storage,
export to a share and import with copy, the rest of Replica (suspend, resume, resynchronize, the unplanned failover),
clustered moves, and the vTPM guardian. It changes this ADR in one place: the hard guard "no change to a clustered VM"
gets one exception, placement of a clustered VM through the cluster itself (live and quick migration of its role, its
storage to a cluster shared volume, starting its role), and only between nodes that run an EasyRMM agent. Every other
guard here, the shielded-VM guard included, stays as written unless the owner decides otherwise (ADR-0115, question 3).
