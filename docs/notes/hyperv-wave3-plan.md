# Hyper-V wave 3: build plan

The design is [ADR-0115](../architecture/adr/0115-hyper-v-wave-3-moves-clusters-and-the-vtpm-guardian.md); the
machinery it builds on is [the failure-safety contract](hyperv-safety-contract.md). This note splits the build into work
packages, each small enough for one builder, says what each depends on and what each proves, and lays out the
real-host proofs and the cluster lab.

Rules for every package (from the builder brief and the module's history; not repeated in each row):

* Review what exists first; reuse hvlib, the runner, the gate, `peer_device_ids`, the shared `kit` and the area
  pattern. No new framework.
* Every new host step has a Test-Step, a safe-state text, an `onFail`, and (if it changes anything) a rollback. Every
  new step name goes into contract section 6.6. Every new `Stop-With` code has a plain text in the area's
  `refusals.ts` (the Go test checks it) and, if it is a pre-journal refusal, joins `notStartedCodes`.
* Stand-ins (`scripts/ci/hyperv-standins/standins.d/<area>.ps1`, enums appended to `enums.txt`, never reordered)
  model only what a real host was seen to do (the spike's notes), never the reverse.
* Coverage floors per touched Go package; CHANGELOG bullet under `## [Unreleased]`; the ADR gets an as-built amendment
  for what changed while building.
* Real-host work only where the package says so, under the lab rules at the end.

## Order

```
R0 (wave 2 follow-ups) ─────────────────────────────────────────────┐
W3-0 spike (HV1, HV2) ──┬─────────────┬──────────────┬───────────┐   │
W3-1a server pairs ─────┤             │              │           │   │
W3-1b host pairs ───────┤             │              │           │   │
                        ├─ W3-2 trust ├─ W3-3a ─ W3-3b migrate    │   │
W3-4 storage (any time) │             │                          │   │
                        ├─ W3-5 share export / import copy        │   │
                        ├─ W3-6a TPM reads + grant ─ W3-6b guardian copy
                        │                          └──────────────┼─ W3-7b unplanned failover
W3-7a replica suspend/resume/resync (after R0) ───────────────────┘
W3-8a cluster reads (stand-ins) ─ W3-8b cluster moves (after 1a, 1b, 6a)
P1 non-cluster proofs (after 2 to 7) ─ P2 cluster lab: S12, proofs, teardown (after 8b) ─ release
```

W3-4, W3-7a and W3-8a do not wait for the spike. W3-1a and W3-1b can start with the spike. Everything that touches two
hosts waits for the spike's answers on the points it lists.

## Work packages

| ID | Package | Needs | Builds | Proves in CI | Needs a real host |
|---|---|---|---|---|---|
| R0 | Wave 2 follow-ups | — | `replica_remove` row for a placeholder (replica, `waiting_for_initial_replication`); the stranded switch-over's one **Recover** (two audited requests, the existing gates); ADR-0117 and its tests no longer claim the agent's own check is the split-brain guard | table test both sides; vitest for Recover; Go: Recover sends nothing the gates would refuse | Recover on HV1/HV2 after a destination restart mid switch-over (C3.2 repeated) |
| W3-0 | Spike | — | Nothing in the product. A findings note (`docs/notes/hyperv-wave3-spike.md`) answering S1 to S11 with commands, outputs and timings, and stand-in fixtures from them | — | All of it (HV1, HV2) |
| W3-1a | Server: pairs | — | `pairOpId` binding and order (`receive_not_ready`, `receive_stale`, `pair_mismatch`); the one-open-operation exemption for a pair; `op_pair_end` dispatch by the watcher (system caller) and by a person; the move verdict and `hyperv_move_unresolved`; the 30-day move IDs in `_registeredVmIds`; `peer_inventory_stale` for a pair's leftovers; the guest link carried to the new host; permission `hyperv.trust` (Org Admin, Super Admin); the organization setting's new label | Go integration on testdb: every refusal, the watcher's release only after a read of A, the verdict table, RBAC (a site manager has no `hyperv.trust`), audit rows on both hosts | — |
| W3-1b | Host: pairs | — | `op_pair_end` in the `ops` package (`vm_arrived`); the `await` step type (registered-by-ID test, folder-growth progress); hvlib: find a migration job of a VM after `startingAt`, attach by ID; the two-host model in the stand-in harness (two journals, one shared VM table) | CI real: `await` done when a VM by that ID is registered (made locally), `op_pair_end` ends it and deletes the hold, a restart marks it `interrupted`; stand-ins: the pair across two modeled hosts | — |
| W3-2 | Trust and migration settings | 1a, S1, S4 | `trust` package (`host_trust_status`, `host_trust_grant`, `host_trust_revoke`, the expiry script and task with its dry run and defer); `migration_configure`; the Host **Migration** card | CI real: grant and expiry on a local group with a local SID (the AD lookup is a stand-in), expiry defers while a hold is live, removes only what it added, the dry-run refusal; `trust_not_domain` on the hosted runner (not a domain member); Go: tier 3, Org Admin only; vitest | Grant on HV2 for HV1 with the SID checked in AD; `trust_sid_mismatch` with a wrong name; expiry at the deadline and after a restart past it; migration settings on both |
| W3-3a | Migration, host side | 1b, 2, S1 to S3, S10, S11 | `migrate` package scripts: `vm_migrate_check`, `vm_migrate_receive` (`folder`, `await`), `vm_migrate` (`move`), resume by attach only (`move_not_resumable`), leftover candidates on both sides; stand-ins for the job's phases and failures | CI real: the check's refusals with no destination, the steps' journals and safe states up to the CIM call; stand-ins: copy failure, cancel before and after the handover, lost job ID, runner killed mid-job | (with W3-3b in P1) |
| W3-3b | Migration, server and web | 1a, 3a | The gate for both halves (both sites, same domain, encryption rule, `vm_session_open`, replication, vTPM pre-check hook); the **Move to another host** wizard; Tasks showing pairs; refusals | Go integration: the full pair flow on testdb with a fake host; vitest: the wizard's checks, Cancel shown only before the handover, the three results | P1 |
| W3-4 | Local storage | — | `vm_move_storage` `scope`; `vhd_move`; UI (**Configuration only**, **Move disk**) | CI real, completely: both moves, cancel, leftovers, a running VM | — (one confirmation run on HV1 in P1) |
| W3-5 | Share export, import with copy | 1a, S7, S8 | `vm_export_share` (`Test-SharePath`, organization check, UNC rollback inside its own folder only, the manifest); `vm_import` mode `copy` (kind `import_copy`: BITS, verify, promote, wave 1's sequence); `share_unencrypted`; UI | CI real if a loopback share works as SYSTEM (S8): export to it, import with copy, a size mismatch, a broken disk, roll back at each step, the rollback never deletes outside its own folder; else stand-ins | Export from HV1 to a share made on HV2 with the File shares module, import with copy on HV2, a restart of HV2 during the copy |
| W3-6a | TPM reads and the per-VM grant | 1a, S6 | `vm_tpm_status`, `host_guardians`, `guardian_export_public`; `vm_tpm_grant_host` (kind `tpm_grant`); the server's "can the destination open it" check wired into migrate, cluster move, Replica enable and both failovers (`tpm_destination_cannot_open`, `replica_tpm_unprotected`); the VM **Security** card | CI real: a second guardian made with `New-HgsGuardian` stands in for B; the grant adds it, the VM still starts, Roll back puts the old protector back byte for byte, `tpm_owner_missing`, `guardian_mismatch` | A vTPM VM granted to HV2, moved, started on HV2; the guest's TPM endorsement key hash the same before and after |
| W3-6b | Guardian copy | 6a, 1b | `guardian_receive` (`key`, `await`), `guardian_send`, `guardian_import`, `guardian_remove` (`guardian_in_use`); the envelope (AES-256-CBC with HMAC-SHA-256, encrypt then MAC; keys wrapped with RSA-OAEP-SHA-256, as ADR-0115 section 8 says); audit of thumbprints and the envelope's length and hash only; UI | CI real: the round trip between two guardians on one host; the imported keys are not exportable; the one-time key is gone afterwards; a tampered envelope fails; `guardian_in_use`; Go: no key material in any audit row, log line or stored result after the import | HV1's guardian copied to HV2; a running vTPM VM moved live and started there with the same endorsement key |
| W3-7a | Replica: suspend, resume, resync | R0 | `replica_suspend`, `replica_resume` (also from Error), `replica_resync`, `replica_recovery_points`; table rows both sides; UI | table test; stand-ins for each state; vitest | Suspend and resume; Error (pull HV2's network in vCenter) then resume; resync |
| W3-7b | Unplanned failover | 7a, 6a, S9 | `replica_failover_unplanned` (the three gates, the inverted ADR-0117 read, `SPLIT-BRAIN <vmName>`), `replica_failover_complete`, the split-brain watcher and `hyperv_replica_split_brain` (a migration only if the alerts index needs the new kind); UI | Go integration: each gate refuses on its own, a successful primary read refuses, the alert fires on two running copies and clears; stand-ins for the states S9 saw | HV1 powered off in vCenter: failover on HV2 to the latest and to an older point, Roll back, failover again, Complete; HV1 back: the alert, **Turn off the copy on HV1**, protection again with reverse |
| W3-8a | Cluster reads | — | `cluster_status`, node-to-device mapping, the **Cluster** section (read only) | stand-ins modeled on Microsoft's documented classes; vitest | P2 |
| W3-8b | Cluster moves | 8a, 1a, 1b, 6a | `cluster_vm_move` with `cluster_receive`, `cluster_vm_move_storage` (`Test-CsvPath`), `cluster_role_start`; the `cluster` job kind in the runner; UI | stand-ins: live and quick moves, a failed quick move leaving the role offline, cancel of a live move, CAU running, a node not enrolled | P2 (S12 first; fix what S12 contradicts before the proofs) |
| P1 | Non-cluster proofs | 2 to 7 merged | The proof matrix below on HV1 and HV2 | — | Yes |
| P2 | Cluster lab | 8b merged, P1 done | Build the lab, S12, the cluster proofs, tear down | — | Yes |

Sizes: R0, W3-4, W3-7a, W3-8a small; W3-1a, W3-1b, W3-2, W3-5, W3-6a, W3-7b medium; W3-3a, W3-3b, W3-6b, W3-8b
large. Nothing is split further: each large one is one area with one set of stand-ins.

## The spike (W3-0)

On HV1 and HV2 only, with throw-away VMs in the lab's staging folders, before any wave-3 host script is written. Each
item ends with the commands, what Hyper-V answered, and the decision it settles. If S1 shows that a move started as
SYSTEM needs local Administrators or a domain change, **stop and ask the owner** before W3-2 starts.

| Item | Question | Settles |
|---|---|---|
| S1 | Does a shared-nothing migration started as SYSTEM on HV1 succeed with HV1$ only in HV2's Hyper-V Administrators, authentication Kerberos, no constrained delegation? Both directions; with and without HV2$ in HV1's group | The whole trust design (ADR-0115 §2) |
| S2 | Which `Msvm_MigrationJob` property or phase marks the handover; what a cancel just before and just after it does | When the console stops offering Cancel |
| S3 | `CheckVirtualSystemIsMigratable`'s answers: no trust, migration off, CredSSP set, a missing switch, too little space, a vTPM VM the destination cannot open | `vm_migrate_check`'s codes and message numbers |
| S4 | The internal name of Hyper-V's migration listener firewall rule on Server 2025 | `migration_configure` |
| S5 | With the SMB performance option and SMB encryption required on HV2, does a packet capture (ADR-0110) show no clear memory pages? And with TCP/IP, clear pages | Whether an organization that refuses unencrypted traffic can migrate at all |
| S6 | `Set-VMKeyProtector` with a granted protector: VM must be off? A moved vTPM VM's endorsement key the same? Are local guardian keys exportable? The envelope's size. Reading a planned VM's protector during import | The grant, the copy and `import_check` |
| S7 | A SYSTEM BITS job from a UNC source (machine account access), across a restart of the destination | `import_copy`'s `copy` step |
| S8 | `ExportSystemDefinition` to a UNC path as SYSTEM; a loopback share on a hosted `windows-latest` runner | `vm_export_share`, and what CI can prove |
| S9 | The replica's mode and state with the primary powered off; `Start-VMFailover -VMRecoverySnapshot`; `Stop-VMFailover`; `Complete-VMFailover`; reverse with the old primary back | The unplanned failover's whitelist and steps |
| S10 | What the destination shows while a move comes in (folder growth, a planned VM, nothing) | The `await` step's progress |
| S11 | What Hyper-V leaves on the source after a move (empty folders, nothing) | Leftover candidates |

S12 (the cluster's move and cancel calls without waiting, and a clustered VM's storage-only migration) belongs to P2.

## Real-host proofs (P1)

A throw-away EasyRMM server built from the release candidate drives HV1 and HV2; never the production host. For every
operation below, each injection is run once and the result must be the safe state the ADR names, with records,
journals, holds and Leftovers agreeing on both hosts.

| Operation | Kill agent A | Kill agent B | Kill runner | Server blocked | Restart A | Restart B | Pull B's NIC | Cancel |
|---|---|---|---|---|---|---|---|---|
| Live migration (running VM) | yes | yes | A, then B | yes | during copy | during copy, right after handover | during copy | during copy, after handover |
| Offline migration (off, saved) | — | — | A | — | during copy | during copy | during copy | during copy |
| Storage move, disk move | yes | — | yes | — | during copy | — | — | during copy |
| Export to a share on B | yes | — | yes | — | during write | during write | during write | during write |
| Import with copy on B | — | yes | yes | yes | during copy | during copy, during verify | during copy | Roll back at each step |
| Per-VM TPM grant | — | — | yes | — | — | — | — | Roll back after grant |
| Guardian copy | yes | yes | — | between send and import | — | before import | before import | before import |
| Unplanned failover | — | yes | yes | yes | (A is off) | during fail_over | — | Roll back before Complete |
| Trust expiry | — | yes | — | yes | — | past the deadline | — | Revoke during a move (refused) |

Also: a move in each direction; a VM with two disks on two volumes; a VM with a checkpoint; a VM linked to a guest
agent keeps its link; Tasks shows the pair on both hosts; every row of the audit log is on both hosts.

## Cluster lab (P2)

The owner's plan: an iSCSI target on DC2, HV1 and HV2 as the two nodes. Non-cluster proofs first (P1), then this,
then tear it down.

1. **Before**: vCenter snapshot `hyperv-clean` of HV1 and HV2 (not DC2: a domain controller is never reverted, which
   would roll back the directory); inventory of the owner's guests, agents and services on all three (the
   harness-on-real-hosts check), and of DC2's roles, disks and iSCSI configuration; nothing else is changed in the lab
   while it is clustered.
2. **Build**: the iSCSI Target Server role on DC2 with two virtual disks (witness, CSV) on a volume with space; the
   Failover Clustering feature on HV1 and HV2; validation; a two-node cluster with its address from DHCP; the disk
   witness; the CSV; a clustered test VM (at least 512 MB) and a clustered vTPM test VM made available on both nodes.
3. **S12**, then fix what it contradicts in W3-8b (a branch, CI, merge) before the proofs.
4. **Proofs**: `cluster_status`; live move both ways; quick move; cancel of a live move; restart of the target node
   during a live move; a quick move that fails (target node paused mid-move) and `cluster_role_start`; storage move to
   the CSV; the vTPM role moved after HV1's guardian is copied to HV2; `node_not_enrolled` (agent stopped on one node); `cau_running` (stand-in
   only: no CAU in the lab).
5. **Tear down**: destroy the cluster; revert HV1 and HV2 to `hyperv-clean` (then check each one's secure channel with
   the domain and repair it if the machine password changed meanwhile); on DC2, remove the iSCSI target, its virtual
   disks and the iSCSI Target Server role if it was not there before; delete the cluster's computer object and DNS
   records from the test domain; compare the inventory from step 1 (the owner's agents running, no stale or duplicate
   device records, no leftover holds or journals).

## What stays unproven

Stated in the Hyper-V tab's help and in the release notes: clusters of three or more nodes, Storage Spaces Direct,
RDMA and SMB Direct, Cluster-Aware Updating against the holds, HGS and shielded VMs, Server 2016 to 2022 and moves
between versions, processor-compatibility refusals (the lab's hosts have the same processor), workgroup hosts, and
timings of very large VMs.

## Lab rules (binding for W3-0, P1 and P2)

* Never the production host 140.235.236.30; never Proxmox VMs 100, 102, 103.
* Never touch the owner's guests on HV1 and HV2 (hv-guest-1, hv-guest-2, hv-lin-a, hv-win-a) or their agents. Test
  VMs are dedicated, at least 512 MB (HV2 triple-faults tiny guests), on the internal switch only; never bridged onto
  the owner's network. The NAT `EasyRMM-Test-NAT` on HV1 stays.
* Staging only in `C:\Windows\Temp\EasyRMM-<who>-<random>`; never `ProgramData\EasyRMM`.
* No static address on 172.16.0.0/24; cluster addresses from DHCP. HV1's address moves with DHCP: look it up, do not
  assume it.
* No GPO linked to `OU=EasyRMM-Test`.
* Scripts and the agent service are checked on every host before and after each block; anything broken is put back
  at once, not kept broken as evidence.
* vCenter snapshots `hyperv-clean` per block (the owner allowed snapshot and revert of HV1 and HV2).
* Proof tools that outlive a session go in `scripts/proof/` (the wave 2 drivers were lost with a scratch folder);
  no secrets in them.
