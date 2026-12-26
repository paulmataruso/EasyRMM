# Hyper-V wave 3: spike findings (W3-0)

Run on 2026-12-26 on the two lab hosts (HV1 = EASYRMM-HV, HV2 = EASYRMM-HV2; nested Windows Server 2025, build 26100,
standalone, domain `easyrmm-test.lab`), every host command as SYSTEM through a scheduled task, the way the agent runs.
Questions are those of [the plan](hyperv-wave3-plan.md#the-spike-w3-0), for
[ADR-0115](../architecture/adr/0115-hyper-v-wave-3-moves-clusters-and-the-vtpm-guardian.md). Real output for later
stand-ins is in [hyperv-wave3-spike/](hyperv-wave3-spike/).

## Summary

| Item | Answer |
|---|---|
| S1 | **Gate passed.** HV1$ in HV2's Hyper-V Administrators, Kerberos, is all the trust a SYSTEM-started shared-nothing move needs. No delegation, no local Administrators, no domain change. The destination does need inbound SMB (TCP 445) open |
| S2 | No job property marks the handover (`Cancellable` is always true). Live: the source VM's `EnabledState` leaves 2 (to 4), then the VM disappears from the source. A cancel after that is accepted (4096) and **ignored** |
| S3 | `CheckVirtualSystemIsMigratable` catches trust, auth, a missing switch, too much memory. It does **not** catch too little space or a vTPM the destination cannot open |
| S4 | `VIRT-MIGL-In-TCP-NoScope` (TCP 6600, `vmms.exe`) |
| S5 | SMB option with the destination requiring SMB encryption: no clear pages in the capture. TCP and unencrypted SMB: clear pages |
| S6 | VM must be off to set the protector. Same endorsement key after grant and move. Local guardian keys are exportable. PFX 4,993 bytes. A planned VM's protector is readable |
| S7 | A SYSTEM BITS job from a UNC source reads as the computer account and resumed by itself after a restart of the destination |
| S8 | `ExportSystemDefinition` to a UNC path works as SYSTEM with the computer account granted on share and NTFS. Hosted runner half: for CI |
| S9 | The replica's state does not change when the primary is off. Failover with the primary alive **pauses the primary**. `Stop-VMFailover` turns off a running failed-over VM. Reverse after an unplanned failover needs the old primary's VM **removed** |
| S10 | A planned VM, a temporary share and a growing folder; the folder stops growing while memory is copied |
| S11 | The VM's files go; empty folder trees stay on the source. A failed or canceled move leaves empty folders on the destination |

## What the plan and ADR should change

1. **Migration needs SMB-In on the destination** for storage (and for memory with the SMB option).
   `migration_configure` must enable `FPS-SMB-In-TCP` (off on a default Hyper-V host) and `vm_migrate_check` must test
   445; Hyper-V's own check does not fail without it (the first real move did, after 23 s).
2. **`migrate` must set `TransportType` itself** from the host's performance option (5 TCP, 32768 SMB): the value in
   the migration setting data overrides the host setting.
3. **Pre-checks Hyper-V will not do:** space on the destination, and the vTPM key protector. Both checks succeed; the
   vTPM move then fails at about 4 %.
4. **Cancel:** offer it only while the source still shows the VM in its starting `EnabledState` (live: 2; saved: 6). Do
   not read the cancel's return value or `Cancellable`; judge from a read of both hosts.
5. **`await` progress:** folder growth stops for the whole memory phase (90 s here for 2 GB). The hold must not depend
   on growth alone; also count "a planned VM with this ID exists" as alive.
6. **Unplanned failover:** `Replicating` must be on the whitelist (it is what a replica of a dead primary shows), so the
   state gate protects nothing by itself. The warning text must say that if the primary is alive, Hyper-V will pause
   the running VM there.
7. **Roll back of an unplanned failover** turns off the running VM and discards what it wrote. Say so before sending it.
8. **Protect again:** wave 2's `replica_reverse` with `switchOver=false` is not enough after an unplanned failover. The
   old primary's VM has to be removed first (its disks stay as leftovers, a full initial replication follows).

## S1: trust for a SYSTEM-started shared-nothing move

Settings on both hosts (originals: migration off, CredSSP, Compression, no networks, `UseAnyNetworkForMigration` off):

```powershell
Enable-VMMigration
Set-VMHost -VirtualMachineMigrationAuthenticationType Kerberos -UseAnyNetworkForMigration $true
# on the destination only
Add-LocalGroupMember -SID S-1-5-32-578 -Member <SID of EASYRMMTEST\EASYRMM-HV$>
```

The move: `Msvm_VirtualSystemMigrationService.MigrateVirtualSystemToHost` with `MigrationType` 32771, new
`HostResource` paths for each disk and new configuration, snapshot and smart-paging roots. A running Gen 2 VM.

| Case | Result |
|---|---|
| HV1 to HV2, HV1$ not in HV2's group | job fails in 0.1 s, `ErrorCode` 32769, `Access is denied. (0x80070005)` (21024, 20306, 20304) |
| HV1$ added, HV2 inbound 445 blocked (default) | fails after 23 s, 32768, `Failed to create folder '\\EASYRMM-HV2\EASYRMM-HV.<n>$\C\...': The network path was not found (0x80070035)` |
| `FPS-SMB-In-TCP` enabled on HV2 | **succeeds**, 20 s (blank disk). HV2$ was not in HV1's group |
| HV2 to HV1, HV2$ not in HV1's group | `Access is denied` |
| HV2$ added to HV1's group | **succeeds**, 16 s |
| 2 GB Windows guest, 7 GB disk, both directions | succeeds, about 300 to 325 s on the nested lab, blackout 1.6 to 2.7 s |

Trust is one direction, as the ADR says. `msDS-AllowedToDelegateTo` was empty on both computer objects throughout. For
storage, Hyper-V makes a temporary share on the destination itself (`C:\$VSM$\<source>.<n>$`, the source's computer
account Full) and removes it; EasyRMM does not have to.

## S2: the handover signal and Cancel

Polled `Msvm_MigrationJob` and the source's `Msvm_ComputerSystem` every 30 to 300 ms
([success](hyperv-wave3-spike/migrate-live-success.txt),
[canceled](hyperv-wave3-spike/migrate-cancel-during-memory.txt),
[cancel ignored](hyperv-wave3-spike/migrate-cancel-after-pause-ignored.txt)).

* `JobState` 4 until the end; `Status`, `StatusDescriptions`, `JobStatus` do not change between phases; `Cancellable`
  is true from start to after completion.
* `PercentComplete` on a live move with storage: 1 to 65 disk, 65 to 91 memory, 92 and up handover.
* Source VM during the move: `EnabledState` 2, `OperationalStatus` 11,32774 ("Migrating virtual machine"). At 92 %
  `EnabledState` 4; about 0.2 s later the VM is gone from the source; the job completes 1 to 3 s later.
* Cancel = `RequestStateChange(4)` on the job, returns 4096.
  * at 8 % (disk) and 73 % (memory): `JobState` 8 "Job is canceled" within 2 s, `ErrorCode` 32768, VMMS 21014 and
    21024, VM running on the source, the destination's files removed (empty folder left).
  * at 92 %, `EnabledState` 4: returns 4096 just the same, **the move completes** (`JobState` 7).
* Between 73 % and 92 % was not sampled.
* A saved VM (offline move, events 20414/20416): `EnabledState` 6, the source loses the VM at about 40 % and the job
  runs on to 100 %. The percent is no guide there; the source VM's presence is.

**Decides:** Cancel is offered while the source lists the VM in its starting state; after that the console says it
cannot be canceled. The server never infers "canceled" from the cancel's answer.

## S3: `CheckVirtualSystemIsMigratable`

`CheckVirtualSystemIsMigratable` (same arguments as the move) returns 4096 and a job (`JobType` 302), usually done in
under 1 s. `CheckVirtualSystemIsMigratableToHost` throws "This method is not implemented in any class". Errors come
from the job's `GetErrorEx`; all message IDs are in [migrate-errors.json](hyperv-wave3-spike/migrate-errors.json).

| Case | Answer |
|---|---|
| no trust | `ErrorCode` 32769; 21024, 20306, 20304 |
| destination migration off | 32768 after **42 s**; 20306 with `0x8007274C` |
| source migration off | `ReturnValue` 32770, no job |
| source set to CredSSP | 32768; 20306 `0x8009030E`, 20312 |
| destination set to CredSSP | check and move succeed |
| switch missing on the destination | 32784; 21026, 24000, **33012** |
| more memory than the destination has | 32784; 21026, 24000, **40014** |
| destination volume too small | **succeeds** |
| vTPM VM, destination has no guardian | **check succeeds**; the move fails at 4 %: 32784; 24008, 19718 "key protector ... could not be unwrapped" |

**Decides:** message numbers as above; space and vTPM are EasyRMM's own checks; give the check job at least 60 s.

## S4: the listener's firewall rule

```
VIRT-MIGL-In-TCP-NoScope | Hyper-V (MIG-TCP-In) | TCP 6600 | %systemroot%\system32\vmms.exe | Profile Any
```

It was already enabled on both hosts while migration was off. The hosts also answered on RPC 135 (rules
`VIRT-VMMS-RPC-*`, enabled). `migration_configure` enables `VIRT-MIGL-In-TCP-NoScope` and `FPS-SMB-In-TCP`.

## S5: is memory readable on the wire

`pktmon` on the source, `--comp nics --pkt-size 0`, one port filtered, converted with `pktmon etl2pcap`, searched for
known strings only, then deleted. The `.etl` itself does not hold the packet bytes in a searchable form (a control
with a known string found it only in the pcapng), so a proof must convert first.

The VM had no OS (its memory holds the UEFI firmware), so the strings are the firmware's. About 550 MB captured per
run.

| Run | Port | "This program cannot be run in DOS mode" | UTF-16 "Microsoft" |
|---|---|---|---|
| TCP/IP option | 6600 | found | found (20) |
| SMB option, no encryption | 445 | found (2) | found (17) |
| SMB option, `Set-SmbServerConfiguration -EncryptData $true` on the destination only | 445 | none | none |

In the third run `Get-SmbConnection` on the source showed `Encrypted=True` for the temporary share and for
`LM-<vmId>$`, the share memory goes through. The Compression option was not captured: compression is not encryption.
A 2 GB guest holding a marker string in memory was also tried, but that capture was searched in its `.etl` form before
the control showed this is wrong, so it counts for nothing.

**Decides:** an organization that refuses unencrypted traffic can migrate, with the SMB option and SMB encryption
required on the destination. That setting is for the whole SMB server of that host: `migration_configure` must say so.

## S6: virtual TPM

`vm_tpm_grant_host`, run on a Windows Server 2025 guest (Gen 2, vTPM, local guardian):

```powershell
# destination: public metadata only (5,914 bytes)
Export-HgsGuardian -InputObject (Get-HgsGuardian -Name UntrustedGuardian) -Path peer.xml
# source
$peer = Import-HgsGuardian -Path peer.xml -Name w3s-HV2 -AllowUntrustedRoot          # HasPrivateSigningKey False
$kp   = ConvertTo-HgsKeyProtector -Bytes (Get-VMKeyProtector -VMName w3s-win)        # 5,183 bytes
$new  = Grant-HgsKeyProtectorAccess -KeyProtector $kp -Guardian $peer -AllowUntrustedRoot   # 9,220 bytes
Set-VMKeyProtector -VMName w3s-win -KeyProtector $new.RawData
```

* While running: `The KeyProtector property cannot be modified because the virtual machine is running.` Off: accepted.
* Setting the saved bytes back restores the protector byte for byte.
* Afterwards `Owner` is still the source and `Guardians` holds only the destination: a check that "A can still open it"
  must look at the owner too.
* The imported guardian can be removed while the VM names it; the grant stays. (So `guardian_in_use` is EasyRMM's own
  rule, and Hyper-V will not enforce it.)
* `Get-TpmEndorsementKeyInfo -Hash Sha256` in the guest, `PublicKeyHash` `dc619eff9b610fe7...c5c9`: the same before the
  grant, after it on HV1, after the live move to HV2 and after a cold start on HV2 (`TpmReady` True).
* Local guardian keys: RSA 2048, `ExportPolicy = AllowExport, AllowArchiving`, software key storage provider.
* Both certificates with private keys as one PFX: **4,993 bytes** (made in memory, discarded). The ADR's envelope
  (two RSA-3072 wrapped keys, IV, MAC, base64) is about 8 KB, well under 64 KiB. The public metadata as base64 is
  7,888 characters: check the `_guardian` parameter's length bound.
* Planned VM during import: `$r = Compare-VM ...; Get-VMSecurity -VM $r.VM; Get-VMKeyProtector -VM $r.VM` both work, so
  `import_check` can report the TPM and whether this host holds a key. `Compare-VM` reports **no incompatibility** for
  a protector it cannot open; `Import-VM` succeeds and `Start-VM` fails with "The key protector could not be
  unwrapped".

Not tried: the envelope itself (RSA-OAEP, not exportable import), which CI can prove on one host.

## S7: BITS from a share, across a restart

On HV2 as SYSTEM: `Start-BitsTransfer -Asynchronous -Priority Foreground` from `\\EASYRMM-HV\w3sshare\payload.bin`
(3 GiB), share and NTFS granting `EASYRMMTEST\EASYRMM-HV2$`. The job's owner is `NT AUTHORITY\SYSTEM`.

```
17:07:15 [59]  BITS started the w3s-bits transfer job
         restart of HV2 issued at 2,054,160,384 bytes transferred
17:08:45 [60]  stopped, status 0x40008
17:09:18       boot
17:10:33 [59]  started again, on its own
17:10:47       state=Connecting bytes=2641362944/3221225472     (it kept what it had)
17:11:05 [60]  stopped, status 0x0; state=Transferred 3221225472/3221225472
```

Length matched after `Complete-BitsTransfer`; no hash was compared. BITS was `Automatic` on the host.

**Decides:** `import_copy`'s `copy` step can attach to the job by ID after a restart; it needs no re-queue.

## S8: export to a UNC path

`Msvm_VirtualSystemManagementService.ExportSystemDefinition` as SYSTEM to `\\EASYRMM-HV\w3sshare\exp1`, from HV2.

* Without access for `EASYRMM-HV2$`: job state 10, `ErrorCode` 32769, `Failed to create export directory with error
  'Access is denied.'(0x80070005)`.
* With the computer account granted on the share and on NTFS: succeeded in 7 s (small VM), layout
  `<dest>\<vm>\{Snapshots, Virtual Hard Disks, Virtual Machines}`. `Get-SmbConnection`: dialect 3.1.1, signed, not
  encrypted.
* The export of a **running** VM with runtime information included its memory (`.VMRS`, 75 MB) as a plain file on the
  share, and the `.vmgs`.
* `Test-Path` on a folder that does not exist yet is False both with and without access: the check must test the share.

Loopback share on a hosted `windows-latest` runner: **not answered here**, for CI.

## S9: unplanned failover

HV1 primary, HV2 replica, Kerberos on port 80, 30 s. HV1 was shut down through vCenter (guest shutdown, so its own
VMs saved and restored) and powered on about 6 minutes later. All states, messages and errors:
[replica-unplanned.txt](hyperv-wave3-spike/replica-unplanned.txt).

* With the primary off the replica stays `Replicating` / health `Normal`; only `LastReplicationTime` stops.
* `Start-VMFailover` also works while the primary is up. The state flips a few seconds after the cmdlet returns, and
  at its next cycle the primary **pauses its VM** (VMMS 32392) and goes to `Error`. `Resume-VM` and
  `Resume-VMReplication` there undo it.
* `Start-VMFailover -VMRecoverySnapshot <Replica snapshot>` works (2.6 s). Recovery points are the replica's snapshots
  of type `Replica`; failover adds one of type `Recovery`. Hourly points were not waited for.
* `Stop-VMFailover` succeeds on a **running** failed-over VM and turns it off. State returns to `Replicating`.
* `Complete-VMFailover`: `FailedOver`, all recovery points gone.
* Old primary back with automatic start: its copy runs until the first replication cycle (under a minute), then Hyper-V
  pauses it. The split-brain window exists and is short, but only when the two can reach each other.
* `Set-VMReplication -Reverse` was refused in every variant that kept the old primary's VM; with it removed, the
  reverse and the initial replication succeeded. A failed attempt already changes the replica's `ReplicaServer`.
* Replica needed no group membership on either side.

**Decides:** whitelist `Replicating`; steps and Roll back as planned but with the two warnings above; protect again =
remove the old primary's VM (tier 3, disks kept), reverse, initial replication. Not tried: an initial copy seeded from
the old disks, and failover states from `Suspended` or `Error`.

## S10: what the destination shows

[Watcher output](hyperv-wave3-spike/migrate-destination-view.txt), one line per change.

* Within a second: `Msvm_PlannedComputerSystem` (`EnabledState` 6) with the VM's name and ID, the temporary share, and
  `.vmcx .vmgs .VMRS` under the destination folder. `Get-VM` shows nothing. No `Msvm_MigrationJob` on the destination.
* The `.vhdx` then grows steadily for the whole disk phase.
* Memory phase (about 90 s here): **no byte changes** in the folder.
* Handover: `Get-VM` shows `Starting`, the planned VM is gone, then the share goes, then `Running`. VMMS 20418
  (destination) and 20415 with the blackout time (source).

## S11: what stays behind

* Source, after success: every file of the VM is gone; the folders `<vm>\{Planned Virtual Machines, Snapshots,
  UndoLog Configuration, Virtual Machines}` stay, empty (for a VM that was never moved before: `<vm>\Virtual
  Machines`).
* Destination, after a failed or canceled move: `<path>` and `<path>\<vm>`, empty.
* No temporary share and no planned VM stays on either host.

**Decides:** leftover candidates are folders only; offer them when empty.

## How the hosts were left

Every `w3s-` VM, disk, folder, share, planned VM, group membership, replica relationship and authorization entry
removed. Migration (off, CredSSP, Compression, `UseAnyNetworkForMigration` off), Replica server (disabled, no storage
location, not any server), firewall rules `FPS-SMB-In-TCP` and `VIRT-HVRHTTPL-In-TCP-NoScope` (disabled), SMB
encryption (off) and both Hyper-V Administrators groups (empty) are as recorded before. What Hyper-V itself leaves
after enabling Replica once, such as the `Hyper-V Replica Service` SPN on the computer accounts, was not removed. The
owner's guests on HV1 were saved and restored by the one shutdown of HV1; `vmms` and both EasyRMM services ran at
every check.
