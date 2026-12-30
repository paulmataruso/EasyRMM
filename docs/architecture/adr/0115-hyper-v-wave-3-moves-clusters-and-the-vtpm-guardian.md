# ADR-0115: Hyper-V wave 3: moves between hosts, clustered moves, the rest of Replica and the vTPM guardian

* Status: Accepted (2026-12-23: the owner answered the three questions below, each as recommended). Built: the pairs
  (W3-1a, W3-1b; section 1.2a gives what was decided while building them). Nothing else here is built yet. The build
  plan is [hyperv-wave3-plan.md](../../notes/hyperv-wave3-plan.md).
* Asked for by the owner (2026-12-05): "I also want a full build out for a hyper-v module. We should be able to fully
  manage a hyper-v server via our UI." And: "Safety is kind of critical with this module."
* **The owner's decisions this ADR is bound by** (recorded at the time; nothing else here is his unless the text says so):
  * the eight failure-safety rules of the module (section 1), which apply to every wave;
  * host trust: "Hyper-V Administrators only, SID verified in AD, Org Admin, time-limited; ask again if local
    Administrators is needed";
  * moves and failover are tier 3: step-up, typed confirmation, audit on both hosts;
  * the vTPM guardian copy is in wave 3: Org Admin with step-up, same organization only, the PFX passed encrypted and
    never stored at rest, audited on both hosts;
  * a VM plus its disks moving between hosts is enough; Hyper-V over SMB comes later;
  * clustered moves are built in wave 3; the lab is an iSCSI target on the test domain's DC2 with the two test hosts as
    nodes; non-cluster proofs first, then the cluster, then tear it down;
  * Replica and migration traffic may be unencrypted, with a warning and an organization setting to refuse it;
    certificate Replica comes next.
  Everything else is *decided in review* and can be overturned by the owner. The three points that are truly his call
  are at the end, each with a recommended answer.
* Builds on: [ADR-0099](0099-hyper-v-management.md) (the module, its actions, tiers and hard guards),
  [ADR-0117](0117-hyper-v-replica-switch-over-primary-read.md) (the server's fresh primary read and the break-glass
  cancel), [the failure-safety contract](../../notes/hyperv-safety-contract.md) (journal, runner, holds, `op_*`
  actions, leftovers), [ADR-0101](0101-firewall-library-editing-and-inbound-policy.md) (`winmod/hostrun`),
  [ADR-0081](0081-the-keystore.md) (the keystore), [ADR-0110](0110-packet-capture.md) (packet capture, used as proof),
  ADR-0073 (winmod), ADR-0076 (tiers), ADR-0055 (step-up).
* Amends:
  * ADR-0099: its hard guard "no change to a clustered VM" gets one exception (section 7: placement through the cluster);
    §13's "v2" list (live migration, Replica enable, failover and reverse, cross-host moves) and "later" items
    (cluster operations, import that copies, UNC export and import) are decided here.
  * ADR-0117: its one-operation exception (a server read on the critical path) gets a second, mirror-image user: the
    unplanned failover refuses when that read *succeeds* (section 6.2).
  * The safety contract: new operation kinds and step names (contract 6.6), one new `ops` control (`op_pair_end`),
    and the job-kind `cluster` it reserved is put to use.

## Context

### What exists (main, rc.49)

* **Wave 1**: lifecycle, create, settings, checkpoints, disks, switches, export to a local folder, in-place import,
  storage move on the same host (`vm_move_storage`), host settings and health.
* **Wave 2**: external switches behind the `hostrun` revert, the ISO library (BITS), and Replica: configure a host to
  receive, enable, status, test failover, planned failover in two halves (`replica_failover_planned` on the primary,
  `replica_reverse` on the replica with `switchOver`), reverse, remove. ADR-0117 added the server's fresh read of the
  primary before a switch-over and the `SPLIT-BRAIN <vmName>` break-glass cancel.
* **The machinery** every long operation uses (contract, as built):
  * the console makes an `opId`; the server's gate (`server/internal/hyperv/gate.go` `CheckOperation`) locks the host,
    runs the preflight (`preflight.go`: online, agent version, EasyPatch hold capability, restart pending, one open
    operation per VM, cluster rules), refuses a repeated `opId` (`operation_exists`) and inserts a
    `hyperv_operations` record in the job's transaction;
  * the starting script (`Start-HvOperation`, hvlib) writes the host hold, then the journal entry, and hands it to the
    pinned runner (`ops/runner/_hvrun.ps1`), a SYSTEM scheduled task that runs the steps file of the operation's kind,
    one step at a time, journals each (`starting` flushed before anything starts, the job's ID flushed before
    `running`), watches VMMS jobs and BITS jobs by ID, runs long calls in work tasks, and never continues after a boot
    (`host_restarted` makes the entry `interrupted`);
  * the server's watcher (`opwatch.go`) reads `op_status` every minute and settles records from the journal; it only
    ever sends a read or the housekeeping close;
  * Resume, Roll back, Close, hold release and job cancel are explicit `ops` actions carrying the record's `epoch`;
  * leftovers are the `leftoverCandidate` outputs of journals, deleted only through `Remove-FileSafely`, which refuses
    any file a registered or planned VM uses, any `.vmcx .vmrs .vmgs .vsv .bin` named by a VM ID in the server's
    `_registeredVmIds`, anything on a cluster volume or under a reparse point, and anything under an SMB share;
  * a two-host operation records the other host in `peer_device_ids`: the server's hold, lock, busy checks and audit
    then cover both (`jobs/hyperv_hold.go` `heldDeviceSQL`, `operations.go` `auditOp`), and the caller needs the
    action's permission at the peer's site too (`replica_gate.go` `checkReplicaPeerRecord`).

### What is missing

* Anything that moves a VM to another computer: live migration, offline moves, export to a share and import with a
  copy, clustered moves.
* Moving only part of a VM's storage on the same host.
* Replica: suspend and resume (the ADR-0099 table listed them; they were not built), resume from Error (proof finding
  C3.3), resynchronize, and the unplanned (disaster) failover with its completion.
* Anything that lets a VM with a virtual TPM start on a host other than the one that made its key protector.
* **A host hold on the other host.** Wave 2's two-host operations hold the peer on the server only. The host-side hold
  (the registry `Hold` key that EasyPatch's `RestartHandler` and the restart scripts read) is written only on the host
  that runs the operation, and the runner's pruning deletes a hold that has no journal entry
  (`_hvrun.ps1` `Invoke-Pruning`). So a destination host can be restarted by EasyPatch in the middle of a move today.
  Wave 3 closes this (section 1.2).

### Constraints

* A runner works on one computer, and no script reaches another computer's journal. Cross-host order is the
  server's (the wave 2 pattern).
* Live migration between standalone hosts needs both in the same Active Directory domain or trusting domains
  (Microsoft's own requirement). Windows Server 2025 turns Credential Guard on by default on domain members, which
  breaks CredSSP live migration.
* The test hosts HV1 (EASYRMM-HV) and HV2 (EASYRMM-HV2) are nested Server 2025, standalone, in `easyrmm-test.lab`, with
  one network adapter each. There is no cluster and no Host Guardian Service.

## Decision

### In short

1. **Every move between two hosts is a pair of operations**: a *receive* operation on the destination and a *send*
   operation on the source, each with its own `opId`, record, journal, host hold and safe states. The server binds
   them, orders them, releases the receive when the send ends without moving the VM, and judges the move from both
   journals and fresh reads of both hosts, never from one record.
2. **Authentication is Kerberos, started as SYSTEM on the source.** The destination trusts the source's computer
   account through a time-limited membership of its local Hyper-V Administrators group, granted by an Org Admin after
   the account's SID is checked in Active Directory, and removed by a task on the host when the time is up. CredSSP is
   never used. No account password is stored anywhere.
3. **Live migration** of a running, saved or off VM with its storage (shared-nothing) is one VMMS job through CIM,
   watched by ID; Cancel is offered only until Hyper-V hands the VM over, and Hyper-V's own rule (a migration that
   fails or is canceled before the handover leaves the VM running on the source) is the safety net under it.
4. **Storage on the same host** gains a configuration-only move and a one-disk move.
5. **Export to a share** is a separate tier-3 action whose share must be on a computer of the same organization;
   **import elsewhere** copies the export into a local staging folder by BITS, checks sizes and disk structure, then
   runs wave 1's import sequence on the copy.
6. **Replica** gets suspend, resume (also from Error) and resynchronize, and the **unplanned failover**: allowed only
   when the primary cannot be reached (the server's own read of it must fail) and with the `SPLIT-BRAIN <vmName>`
   acknowledgement, completed by a separate irreversible action, and watched by a split-brain alert when the old
   primary comes back.
7. **Failover clusters**: a cluster read, live and quick migration of a VM role to another node, a clustered VM's
   storage to a cluster shared volume, and starting a role. Placement of a clustered VM is changed only through the
   cluster, and only between nodes that run an EasyRMM agent.
8. **The vTPM guardian.** Keys stay where Hyper-V put them: in each host's own certificate store, or in HGS. EasyRMM
   keeps no copy at rest, the keystore included. A VM with a vTPM moves only to a host that can already open its key
   protector; two ways get it there: a **per-VM grant** (the destination's public guardian is added to the VM's key
   protector; no private key leaves any host) and the owner's **guardian copy** (the source's guardian, encrypted end
   to end to a one-time key that only the destination holds).
9. **Permissions**: one new permission, `hyperv.trust`, held by Organization Administrators (and the Super
   Administrator), for host trust and everything that touches a guardian. Moves use `hyperv.manage` at tier 3;
   failover uses `hyperv.destroy`.
10. **No new framework, and no database migration expected** (new kinds fit the `kind` pattern, pairs live in the
    record's `detail`), except one if the split-brain alert needs the alerts index.

### 1. The machinery every wave-3 operation uses

The eight safety rules, and where each lands:

| Rule | How wave 3 keeps it |
|---|---|
| 1. Hand off to VMMS or cluster jobs via CIM, never `-AsJob` | Migration: `Msvm_VirtualSystemMigrationService.MigrateVirtualSystemToHost` (VMMS job). Storage: the same method, storage only. Export: `ExportSystemDefinition`. Import copy: a BITS job. Cluster: the cluster's own CIM call with no wait (S12). Every job's ID is flushed to the journal before the step is `running`. |
| 2. No automatic abort; Cancel is explicit and only before the switch-over | Section 1.3 lists the switch-over of every operation and what Cancel does before it. Nothing is ever canceled by a timer. |
| 3. A server record with an idempotency key, settled from the host's job by ID; never re-sent | Each half of a pair has its own console-made `opId`; a retry is `operation_exists` or `already_started`; records settle from `op_status`. |
| 4. A reboot hold on both hosts | Each half writes its own host hold, so both hosts hold (section 1.2); the server's hold covers both through `peer_device_ids`. |
| 5. Multi-step sequences in a host-side runner with a journal and safe states | Every operation below lists its steps and safe states. A step never spans two hosts. |
| 6. Pre-checks before any change | Section 1.4, and each operation's own list. |
| 7. A leftover check that never deletes a live VM's configuration or vTPM | Section 1.5. |
| 8. Fault-injection proofs | Section 11 and the plan's proof matrix. |

#### 1.1 One host, one runner

A step runs on one computer. When an operation needs two computers, it is two operations (section 1.2). Hyper-V itself
reaches the other computer during a migration; EasyRMM's scripts never do, except through Hyper-V's own calls
(`MigrateVirtualSystemToHost`, `CheckVirtualSystemIsMigratable`) and through an SMB path the operator chose.

#### 1.2 Pairs

A **pair** is a *receive* operation on the destination (B) and a *send* operation on the source (A).

* **IDs.** The console makes both `opId`s before it sends anything. Each request carries the other's as `pairOpId`.
  Each record keeps `{pairOpId, role: "receive"|"send"}` in `detail` and names the other host in `peer_device_ids`.
* **Order.** The receive is requested first. The server accepts the send only when:
  * the record named by `pairOpId` exists, is a receive, is on the send's `peerDeviceId`, names the send's device as
    its peer, and carries the same `vmId` and destination path;
  * its journal (from the starting job's own result, or a read within the last two minutes) shows it `running` at its
    `await` step;
  * it was created less than 60 minutes ago (`ReceiveMaxAge`), so a forgotten preparation is not moved into later;
  * no other send names it.
* **One open operation per VM.** `noOpenOperation` treats the two halves of one pair as one: a send does not count
  its own receive as a conflict. Anything else open on the VM, on either host, still refuses (`vm_operation_open`).
* **Holds.** Each half writes its own host hold (`Start-HvOperation`), so EasyPatch's `RestartHandler` and the restart
  scripts on **both** hosts wait. The server's hold covers both hosts through each record's peer.
* **The receive ends by itself when the VM arrives.** Its `await` step is done when the VM, by ID, is registered on
  B and settled (not migrating, configuration root under the destination folder).
* **The receive is released when the move cannot arrive.** New `ops` control `op_pair_end` (opId, epoch): the host
  marks the `await` step failed with `pair_ended`, and the entry ends `failed` (the step is `onFail: end`), which
  deletes B's hold. The destination folder stays a leftover candidate. The host refuses `vm_arrived` if the VM is
  registered on B. The server sends it, as the system caller, only when the send's record is settled
  `failed`, `canceled`, `rolled_back`, `abandoned` or `not_started` **and** a read of A taken after that shows the
  VM still registered on A. A person may also send it (tier 1, `hyperv.manage`, "Cancel the move") while no send
  exists for the pair or the send never started. It changes no Hyper-V work, so ADR-0099's server model holds: the
  server dispatches reads, the housekeeping close, and this housekeeping release.
* **One decision, one confirmation.** The operator types the VM's name once and passes one step-up. The console sends
  that typed subject with both halves (`hyperv.vm_migrate_receive:<vm>` and `hyperv.vm_migrate:<vm>`). This cannot be
  replayed onto another move: a send is refused unless its own receive exists and matches.
* **The server's verdict on a move** uses both journals and fresh reads of both hosts:
  * *moved*: the send succeeded and the receive succeeded (the VM is registered on B);
  * *not moved*: the send ended without success and a read of A shows the VM there;
  * *unresolved* otherwise. An unresolved move raises `hyperv_move_unresolved` on both hosts (critical when the VM runs
    on neither) and the console says what each host last showed. The server never decides where a VM is from a
    record alone (the wave 2 lesson).
* **After a move**, the server moves the guest link (`hyperv_guests` row) from A to B, keeping `guest_device_id`,
  `link_state` and the decision, so a linked guest stays linked.

#### 1.2a Pairs as built (W3-1a, W3-1b; decided in review while building)

Where 1.2 left a detail open, the safer choice was taken; each is listed here so the later packages (W3-2 trust, W3-3a/b
migrate, W3-6b guardian copy, W3-8b cluster) build on what exists.

* **How an action becomes a half.** Its catalog entry sets `winmod.Action.Pair{Role, Partner, Bind}`: `Role` is
  `receive` or `send`, `Partner` the other half's operation kind (`migrate_send` for `migrate_receive`), `Bind` the
  parameters both halves must carry with the same value (the VM's ID, the destination folder). The catalog refuses a
  half that does not start an operation or lacks the required GUID parameters `pairOpId` and `peerDeviceId`. The gate
  needs nothing else; what a kind adds (the same domain, encryption, `vm_session_open`, the vTPM, W3-3b) runs after the
  pair's checks, in the same transaction. A bound value is compared trimmed, in lower case, without a trailing `\` or `/`.
* **The record's `detail`.** Both halves: `pairOpId`, `role`. The receive also keeps `bind` (what its send must match),
  and later `pairEnding` (`person` or `system`, set by `op_pair_end`), `pairEndSentAt` (the server's last release) and
  `moveVerdict`/`moveJudgedAt` (on both halves). The audit rows of both halves carry `pairOpId`, `role` and the peer.
* **Locks.** A half locks both hosts in one order (the hosts' IDs sorted) before any check, so two requests naming the
  same two hosts never wait on each other. A send also locks its receive's record. `op_pair_end` locks B. The server's
  watcher locks a send before its receive, so `op_pair_end`'s gate reads the send without a lock.
* **The receive's checks.** Besides each host's own (`checkStart`): A answers (online, an agent with the failure
  safety, no armed device change, no restart counting down), A was read as a Hyper-V host (`peer_not_hyperv`), no
  record has the `pairOpId` yet (`pair_mismatch`: the receive is always asked for first), and A has nothing open on the
  VM, host-wide or `replica_configure` (`vm_operation_open`).
* **The send's checks.** The list of 1.2, refused `pair_mismatch`, `receive_stale` or `receive_not_ready`. *Running at
  its await step* is taken from a read of B's journal of the last two minutes only: a start result carries no step,
  so the send waits for the watcher's next read (once a minute) or the console's `op_status`. A receive being released
  (`pairEnding`) is `receive_not_ready`. B is not asked to have an inventory: the receive's own start dropped B's
  snapshots (its inventory among them), and the receive's fresh journal is that proof.
* **One open operation per VM.** Only the send exempts a record, its own receive (by `pairOpId`), on both hosts
  (`noOpenOperation` and the peer's check). A receive exempts nothing: its send does not exist yet.
* **`op_pair_end` (the `ops` package, control `pair_end`).** The gate: the record is an open receive of this host
  (else `not_waiting`); the server sends it only when the move is judged *not moved*; a person only while no send
  exists for the pair or the send settled `not_started`; anything else is `move_started` ("cancel it on the source").
  The record is marked `pairEnding` in the request's transaction, and stays marked when the host refuses: a person who
  asked to cancel the move did not want it to start, and starting again is the way back. The host refuses
  `vm_arrived` when the VM is registered **or planned** on B (it may be at the switch-over) and `not_waiting` unless
  the entry is `running` or `interrupted` with an `await` step as its current step. The release deletes nothing and is
  not undone: the destination folder stays a leftover candidate of the receive (W3-6b's one-time key needs its own
  removal step that runs after the release; it is not a leftover file).
* **The watcher** (the `op_status` watcher's minute, `judgeMoves`) judges every settled send of the last 30 days once.
  It asks a host for a read when the verdict needs one, at most every 10 minutes per host; it sends the release, as the
  system caller, to every open receive whose send is judged *not moved*, again after 10 minutes if the receive is still
  open; it audits `hyperv.move_moved`, `hyperv.move_not_moved` or `hyperv.move_unresolved` on both hosts.
* **The verdict table** (`judgeMove`, pure, every row a unit test). A read is *fresh* when it was taken after the send
  settled; a VM a cut list does not show is not known to be absent.

  | Send | Receive | Fresh reads | Verdict |
  |---|---|---|---|
  | open | any | any | pending |
  | succeeded | succeeded | any | *moved* |
  | succeeded | open | any | pending (B's await step decides) |
  | succeeded | ended otherwise | any | *unresolved* |
  | ended without success | succeeded | any | *unresolved* (the journals contradict each other) |
  | ended without success | not succeeded | no fresh read of A | pending; A is read |
  | ended without success | not succeeded | A's fresh read lists the VM | *not moved* |
  | ended without success | not succeeded | A's fresh read does not list it | *unresolved* |

  *Unresolved* is critical when fresh reads of both hosts show the VM not running there. The alert
  (`hyperv_move_unresolved`, one per host and move, kept unique by a lock and a check, not by the alerts' index) is not
  cleared by the server: the watcher only updates its severity and text from later reads, and a person resolves it.
  *Moved* carries the guest link (A's row deleted, B's written with the link, its basis and the decision; audit
  `hyperv.guest_link_moved`).
* **IDs kept for 30 days.** The kinds whose VM IDs go into `_registeredVmIds`: `storage_move`, `write` (exports),
  `import`, `check`, every `replica_*`, `migrate_*` and `cluster_*` kind, and every half of a pair. Wider is safer:
  the list only keeps files.
* **Leftovers of a half.** `leftovers_delete` with an item of a half is refused `peer_inventory_stale` until both
  halves settled and both hosts were read after the later of the two.
* **The runner (host side).** A step with `await: true` starts no job: its `Test` function decides it every pass, its
  optional `Get-Progress-K-N` reports `{bytes, total}`, and growth moves the hold's `lastProgressAt` (so a slow copy
  into B is not a stall and a stopped one is). A step whose job ID was lost (the runner stopped between the start and
  the write of the ID) is handled on Resume in this order: the step's `Test` (done: the step is done); its
  `Find-Step-K-N` (`Find-MigrationJob`: the VM's newest `Msvm_MigrationJob` submitted at or after the step's
  `startingAt`, compared to the second since Hyper-V reports `TimeSubmitted` in whole seconds; its `VirtualSystemName`
  names the VM, which CI showed for a storage move), whose job is then watched by that ID (`attached`), never started twice; only then is the step started
  again, which W3-3a's `move` refuses (`move_not_resumable`). A boot marks a waiting receive `interrupted`
  (`host_restarted`) like any step; it can be resumed or released.
* **A receive whose send never starts is released by the server** (built after rc.57, where one stayed until a person
  cancelled it, holding restarts on B and Hyper-V work on both hosts). Once a move's receive is `ReceiveMaxAge` old and
  no send record exists for it, or that send is `not_started`, the watcher sends `op_pair_end` as the system, the same
  path as "Cancel the move", again every ten minutes while the receive stays open. The audit row on both hosts carries
  the reason. The release also removes the folder a `migrate_receive` made while it is still empty (a person's cancel
  does the same now). A guardian receive is not expired by this.

#### 1.3 Cancel only before the switch-over

| Operation | Its switch-over | Cancel before it | After it |
|---|---|---|---|
| Live or offline migration | Hyper-V hands the VM to B | `job_cancel` on A's migration job (already on the allow-list: `Msvm_MigrationJob`); the VM stays on A; B is released (1.2) | Not offered. A cancel that reaches Hyper-V too late answers `finished_first` or `cancel_refused`, shown as such. |
| The receive half | The send starts | "Cancel the move" (`op_pair_end` by a person) | Only the send can be canceled. |
| Storage move, one-disk move | Hyper-V switches the VM to the new files | `job_cancel`; the VM keeps the old files | Not offered |
| Export (local or to a share) | Promote (rename of the finished staging folder) | `job_cancel`; Roll back deletes the staged files (1.5) | The export exists; delete it as a file |
| Import with copy | `realize` (the VM is registered) | Roll back: removes the BITS job, the staged copy, the planned VM | The VM exists; delete it with `vm_delete` |
| Cluster live migration | The cluster hands the role to the node | The cluster's cancel of the move (S12) | Not offered |
| Cluster quick migration | The save of the VM begins | Not offered at all: a quick migration is not canceled half-way | — |
| Per-VM TPM grant | `Set-VMKeyProtector` | Nothing to cancel (seconds); Roll back puts the saved key protector back | Roll back |
| Guardian copy | The import into B's store | "Cancel the copy" (`op_pair_end`); B's one-time key is deleted | `guardian_remove`, checked (8.6) |
| Unplanned failover | `replica_failover_complete` | Roll back = `Stop-VMFailover`; the replica waits again | Not offered: completing removes the other recovery points |

The console shows Cancel only while the job reports it can be canceled and before the handover phase (S2 names the
signal); Hyper-V's own refusal is the backstop.

#### 1.4 Pre-checks every cross-host operation makes

On the server, in the job's transaction, before any job exists (each a 409 with a stable code):

* both hosts in the caller's organization, the caller holding the action's permission at **both** sites;
* both hosts online, with an agent that carries the failure safety (`MinAgentVersion`) and EasyPatch's hold, no restart
  counting down, no armed device change (`revert_pending`), and read as Hyper-V hosts (the host scripts and the runner
  come from the server, so wave 3 needs no newer agent unless the spike finds otherwise);
* both hosts in the same Active Directory domain (from the hosts' own reads), else `not_same_domain`;
* the order and binding of the pair (1.2);
* the organization's encryption setting (2.5);
* no open console session to the VM through A (`vm_session_open`, from `hyperv_relay_sessions`: it would drop at the
  handover; the refusal names who has it open), and no agent install running in it (the relay's `vmBusy` rule, the
  other way round). A guest remote desktop session goes over the guest's own network and is not refused;
* no replication on the VM (`replication_enabled`): a replicated VM is moved by a planned failover, not a migration;
* a VM with a vTPM: the destination can open its key protector (section 8.3), else `tpm_destination_cannot_open`;
* a shielded VM: refused (`shielded_vm`); the owner kept them read only (question 3, 2026-12-23).

On each host, in the starting script, before the journal write (refusals settle the record `not_started`): the VM by
ID and name, not busy, the paths (`Test-HostPath`), the space reserve with `_reserved`, the destination folder new or
empty, migration enabled with Kerberos, and Hyper-V's own verdict from `CheckVirtualSystemIsMigratable` (S3), whose
incompatibilities are listed by their message numbers the way `import_check`'s are.

#### 1.5 Leftovers, and what is never deleted

* The existing rule stands: `Remove-FileSafely` only, which never deletes a file that a registered or planned VM uses,
  and never a `.vmcx .vmrs .vmgs .vsv .bin` named by a VM ID the server lists. The `.vmgs` file holds the vTPM's state,
  so this is also what keeps a VM's TPM.
* **Moved VMs are protected while inventories catch up.** The server adds to `_registeredVmIds` the VM ID of every
  move, export, import and Replica record of the organization from the last 30 days, settled or not. Right after a
  move, A's fresh inventory no longer lists the VM and B's may not list it yet; this keeps a file named by its ID on
  either host. It can only keep a file that could have been deleted.
* **Deleting a pair's leftovers** (on either host) is refused with `peer_inventory_stale` until both hosts' inventories
  were read after both halves settled.
* **Shares.** A failed export to a share is rolled back by deleting only inside its own
  `.easyrmm-partial-<opId8>` folder, only by the extension allow-list, and never a file named by a listed VM ID. That
  is the one deletion EasyRMM makes on a UNC path. Anything else on a share is listed, never deleted.
* **Cluster shared volumes** stay `csv_delete_refused`: a leftover there is listed with its reason.
* **Guardian certificates** are never on any leftover path. Only `guardian_remove` removes one, and it refuses while
  any VM on that host, registered or planned, has a key protector that names it (section 8.6).

#### 1.6 Fresh state, never a record alone

Every verdict that decides where a VM is, or whether a VM may run, uses a read of the host taken after the last
relevant record changed (the wave 2 rule, F3). Records say what EasyRMM asked; reads say what is.

### 2. Authentication between hosts

#### 2.1 Decision

* **Kerberos**, set by `migration_configure` on both hosts. EasyRMM never sets CredSSP and refuses to start a
  migration while a host is set to CredSSP (`migration_auth`).
* **The migration is started by the agent as SYSTEM on the source.** SYSTEM's network identity is the source's
  computer account (`A$`). There is no user credential to pass on, so there is no second hop to delegate.
* **The destination trusts `A$`** through membership of its local **Hyper-V Administrators** group (the well-known SID
  `S-1-5-32-578`, found by SID because group names are translated). Microsoft documents membership of Hyper-V
  Administrators (or Administrators) on both computers as what a migration needs. This is the owner's rule: Hyper-V
  Administrators only.
* **S1 (the spike) must prove** that this is enough for a shared-nothing move with storage started as SYSTEM, without
  constrained delegation and without local Administrators. Microsoft's guide asks for `cifs` delegation "to move the
  storage along with the virtual machine", which is for a user started on another computer; S1 finds out whether a
  SYSTEM start needs any of it. **If S1 shows that local Administrators or a domain change is needed, the work stops
  and the owner is asked, as he said.** The fallback that still needs no stored secret is constrained delegation on
  the two computer objects (`msDS-AllowedToDelegateTo` for the other host's migration service and `cifs`), written
  through EasyRMM's Active Directory module by a domain controller's agent and removed with the trust. It is a
  domain-wide change ("use any authentication protocol" is protocol transition), so it is not built unless he chooses
  it.

#### 2.2 Why not the others

* **CredSSP** needs a signed-in user or a stored password with rights on both hosts, and Credential Guard (on by
  default on Server 2025 domain members) blocks it.
* **Constrained delegation by default** needs a Domain Admin change to both computer objects and only matters for a
  user's credential passed through the source; it buys nothing for a SYSTEM start.
* **A stored service account** would be a domain secret on the server, the one thing this design avoids.

#### 2.3 Host trust (`trust` package)

* `host_trust_status` (read): this host's domain, its own computer account SID (from AD, by its own query), the
  members of Hyper-V Administrators, and the live EasyRMM grants with their expiry.
* `host_trust_grant` on B, tier 3, `hyperv.trust`, typed subject B's name, step-up. Parameters: `peerDeviceId` (A),
  `hours` (1 to 24, default 4), `grantId` (console-made).
  * The server passes A's SID from A's own fresh `host_trust_status` read. B resolves `<DOMAIN>\<A>$` in its own Active
    Directory and refuses `trust_sid_mismatch` unless the two SIDs are equal: "SID verified in AD".
  * Refuses a host that is not a domain member (`trust_not_domain`) and a SID that is not a computer account.
  * Writes the grant record `HKLM:\SOFTWARE\EasyRMM\HyperV\Trust\<grantId>` (peer SID and name, expiry, whether
    EasyRMM added the member or it was there already), then adds the member, then arms the expiry.
  * **Expiry** is a SYSTEM task `EasyRMM Hyper-V trust <grantId8>` at the deadline and at start-up past it, running a
    pinned, AST-checked expiry script from the protected folder, dry-run once before the change (the WP-X revert
    pattern; refusal `trust_unavailable` when the dry run fails). It removes the member **only if EasyRMM added it**,
    and **defers** (tries again every 15 minutes) while any Hyper-V hold on the host is live, so a trust never ends in
    the middle of a move. It is not the `hostrun` Change framework: that allows one open change per computer for
    minutes, and a trust lasts hours.
  * Re-granting before expiry extends the same grant.
* `host_trust_revoke` on B, tier 2, `hyperv.trust`: removes a grant now; refused while a pair naming A and B is open
  (`trust_in_use`).
* Trust is one direction. Moving back from B to A needs a grant on A.
* The server keeps no table of grants: the host's registry is the truth and `host_trust_status` shows it.

#### 2.4 Migration settings

`migration_configure`, tier 2, `hyperv.manage`, typed subject the computer's name (the `host_set` pattern):
`Enable-VMMigration`, authentication Kerberos, performance option (TCP/IP, compression or SMB), simultaneous
migrations (1 to 8), and the networks: any, or one CIDR. It enables Hyper-V's own migration listener rule by its
internal name (S4), as `replica_configure_host` does for the Replica listener. It cannot cut the host off (no adapter
changes), so it has no revert. The `status` read already reports these settings.

#### 2.5 Encryption of migration traffic

Live migration over TCP/IP is not encrypted. The owner's rule is to allow it with a warning and an organization
setting to refuse it, so the existing setting `organizations.hyperv_allow_unencrypted_replica` now covers both: its
label becomes "Allow unencrypted Hyper-V replica and migration traffic" (no migration; the column keeps its name).

* Setting off: a migration is refused (`unencrypted_migration_refused`) unless both hosts use the SMB performance option
  and B requires SMB encryption, **and only if S5 proves with a packet capture (ADR-0110) that the VM's memory then
  crosses the wire encrypted**. Without that proof, setting off means no migration.
* Setting on: the console shows the warning; the audit rows carry it.
* Exports and imports through a share: refused when the setting is off and the SMB connection to the share is not
  encrypted (`share_unencrypted`, read from the host's own `Get-SmbConnection` after it opens the share).

### 3. Shared-nothing live migration (`migrate` package)

| Action | Tier | Perm | Where | What |
|---|---|---|---|---|
| `vm_migrate_check` | 0, not stored | manage | A | `CheckVirtualSystemIsMigratable` to B for the chosen paths and switch mapping; answers the incompatibilities and the sizes |
| `vm_migrate_receive` | 3 | manage | B | operation `migrate_receive` |
| `vm_migrate` | 3 | manage | A | operation `migrate_send` |
| `op_pair_end` | 1 | manage (or the system) | B | releases a receive (1.2) |

Running, saved and off VMs all use `vm_migrate`; Hyper-V moves a running VM live and the others offline.

**`vm_migrate_receive` on B** (kind `migrate_receive`). Parameters: `vmId`, `vmName`, `peerDeviceId` (A), `path` (the
parent folder on B), `sizeMb` (reservation), `networks` (`<adapterId>=<switchId>` pairs, comma-separated, B's switches
by ID), `tpmGuardians` (the thumbprints from A's read, when the VM has a vTPM), `pairOpId`, `opId`.

| Step | What | onFail | Rollback | Safe state |
|---|---|---|---|---|
| `folder` (atomic) | Checks again; creates `<path>\<vmName>`, recorded as a leftover candidate; resolves each switch ID to its exact name and records it | end | removes the folder if empty | "Nothing of the VM is on this host. The move has not started." |
| `await` | Waits: done when the VM by ID is registered here and settled. Progress is the growth of the bytes under the folder (S10), so the hold does not lapse during a long copy. | end | none | "This host is ready to receive the VM and holds restarts. The VM is still on A. If the move does not happen, files copied here are leftovers." |

**`vm_migrate` on A** (kind `migrate_send`). Parameters: `vmId`, `vmName`, `peerDeviceId` (B), `destinationServer`
(B's name, checked like `replicaServer`: a dotted name must be B's own reported full name), `path`, `pairOpId`, `opId`.
The server copies the switch names B recorded into the request as `_networkNames` (server-only), so A never looks a
switch up by name; the names are literals in the migration's resource settings.

| Step | What | onFail | Rollback | Safe state |
|---|---|---|---|---|
| `move` (atomic, job `vmms`) | `MigrateVirtualSystemToHost` with `DestinationHost` = B, `MigrationType` 32771 (system and storage), the new configuration root and one new path per disk under the folder; the job's ID is flushed before `running` | end | none | "The VM runs on A while its disks and memory are copied to B. Until Hyper-V hands it over, a failure or a Cancel leaves it running on A as before." |

* **Resume never starts a second migration.** After an interruption, `Test-Step` is done when the VM is no longer
  registered on A. Otherwise the step looks for a migration job of this VM submitted after its `startingAt` (the
  contract's lost-ID rule) and attaches to it. If there is none, it fails with `move_not_resumable` and the entry ends
  `failed`; the operator starts a new move, which begins with fresh checks on both hosts.
* **The source's old folder** is recorded as a leftover candidate (Hyper-V may leave it empty; S11).

**Failure modes and safe states**

| What happens | Where the VM is | What EasyRMM shows and offers |
|---|---|---|
| A pre-check fails on either host | On A, untouched | The refusal; nothing started |
| B's `folder` step fails | On A | B's receive `failed`; leftovers if any |
| The migration job fails or is canceled during the copy | Running on A (Hyper-V's guarantee) | A's send `failed`/`canceled`; the server releases B (`op_pair_end`); B's partial files in B's Leftovers |
| A restarts during the copy | On A, which restarted (the VM went down with A and starts by its own start action) | A's send `interrupted` (`host_restarted`); Resume finds no job and ends it `failed`; B released |
| B restarts or loses its network during the copy | Running on A | The job fails; as above. B's runner marks the receive `interrupted`; the release ends it |
| B restarts right after the handover | On B, off after B's restart | A's send succeeded; B's receive `interrupted`; Resume on B finds the VM and ends `succeeded`. Verdict: moved |
| The agent on A or B is killed | Wherever Hyper-V puts it; the job and the runner do not depend on the agent | Records settle when the agent is back |
| The server is unreachable | As above | Both hosts hold; records settle later; no decision is made without a read |
| The runner on A is killed during the job | The job goes on | A's entry `interrupted` (`runner_stopped`); Resume attaches to the job by ID |
| Cancel after the handover | On B | Hyper-V answers `finished_first` or refuses; the console says so |
| Neither host shows the VM | Unknown | `hyperv_move_unresolved` (critical), both hosts' last reads; nothing is deleted (1.5) |

### 4. Moving storage on the same host (`transfer` package)

Wave 1's `vm_move_storage` (one folder for everything) stays. Added:

* `vm_move_storage` parameter `scope`: `all` (today's behaviour, the default) or `config` (configuration,
  checkpoints, smart paging and guest state; the disks stay). Same kind `storage_move`, same single atomic step.
* `vhd_move`, tier 2, `hyperv.manage`, kind `storage_move`: one disk of the VM (found by its controller and location,
  checked against its path) to a folder. Storage-only `MigrateVirtualSystemToHost` with only that disk's resource
  setting. Several disks are several operations, one at a time (one open operation per VM).
* Both folders of a move stay leftover candidates, as in wave 1. Cancel is the storage job's cancel. Paths on a cluster
  shared volume are for the cluster package only (section 7).

**As built (W3-4).**

* `vhd_move` records the two disk **files** as leftover candidates, never their folders: a folder a disk sits in often
  holds other disks, and Leftovers deletes a folder with everything in it that no machine uses. It has a second step,
  `keep`, that after a finished move marks the disk at its new place as in use, so that it is not offered for deletion
  if it is detached later.
* `scope: config` does not record the old folder when it still holds a disk of the VM, for the same reason.
* `vhd_move` refuses a disk that a checkpoint uses (`checkpoint_chain`): one file of a chain is not moved alone. The
  request names the disk's file as well as its drive (`disk_changed` when they no longer match).
* Both moves refuse a source or a destination on a cluster shared volume (`csv_path_refused`).
* A canceled or failed move leaves the record interrupted, as in wave 1: the VM is where it was, and what the move
  began is offered in Leftovers.

### 5. Export to a share, import elsewhere (`transfer` package)

* **`vm_export_share`**, tier 3, `hyperv.manage` (a separate action, so the tier stays static: wave 1's local
  `vm_export` stays tier 1). Parameters as `vm_export` plus `shareDeviceId`: the computer that serves the share must be
  a device of the same organization on which the caller holds `hyperv.manage`, and the UNC host must be that
  device's name or its reported full name (`share_not_in_org`). This keeps a manager from exporting a domain controller
  to a share outside the organization.
  * Path rule `Test-SharePath`: `\\<host>\<share>\<folder>`, no administrative shares (`C$`, `ADMIN$`, `IPC$`), no `..`,
    no device paths, the same character rules as local paths (`share_path_refused`).
  * The source's computer account writes the share (no stored credential). The console says so and links to the File
    shares module on the share's computer to grant it.
  * Kind `write`, as wave 1: `job` (writes into `.easyrmm-partial-<opId8>\a<attempt>` on the share, rollback
    `delete_staged`, UNC-aware as in 1.5), `promote` (writes `easyrmm-export.json` with each file's relative path and
    size, then renames the folder).
* **`vm_import` mode `copy`** (the action stays tier 2): `path` may be a share of the same organization. New kind
  `import_copy`:

| Step | What | onFail | Rollback |
|---|---|---|---|
| `copy` (writing, job `bits`) | One SYSTEM BITS job with every file of the export into `<local folder>\.easyrmm-partial-<opId8>` (S7) | interrupt | remove the BITS job and the staged files |
| `verify` (work task) | Every file's size against `easyrmm-export.json` when it exists, `Test-VHD` on every disk (`import_size_mismatch`, `vhd_invalid`) | interrupt | — |
| `promote` (atomic) | Renames the staging folder to its final name | interrupt | — |
| `define`, `check_disks`, `adapters`, `realize` | Wave 1's import sequence on the local copy, `register` or `newId` | as wave 1 | `destroy_planned`, then the staged copy |

  Sizes and `Test-VHD`, not a SHA-256: BITS transfers whole files or fails, the export is promoted only when complete,
  and hashing a large disk twice would double the time (decided in review).
* `import_check` also reports the VM's vTPM and whether this host can open its key protector (S6).

### 6. Replica: what wave 2 did not build (`replica` package)

Wave 2 covered configure, enable, status, test failover, the planned failover with its switch-over, reverse and remove.
This adds the rest. Every new row also goes into the `(state, action)` table in both `table.go` and `src/lib.txt`.

#### 6.1 Suspend, resume, resynchronize

| Action | Tier | Perm | Table rows (mode, state) | Runs |
|---|---|---|---|---|
| `replica_suspend` | 2 | manage | primary, replicating | `Suspend-VMReplication` |
| `replica_resume` | 1 | manage | primary, suspended; primary, error | `Resume-VMReplication` (closes proof finding C3.3: no action in Error) |
| `replica_resync` | 2 | manage | primary, resynchronize_suspended (S9 checks whether Error ever needs it) | `Resume-VMReplication -Resynchronize`; Hyper-V does the work |

Plain actions (no operation), `Gated` like `replica_remove`: refused while a failover of the VM is in flight.

#### 6.2 Unplanned failover (the primary is down)

The canonical disaster: the primary host is gone and the replica must run. Wave 2 could not do it (a dead primary
cannot be prepared). It is the riskiest action in the module: if the primary is not really gone, two copies run.

* **`replica_recovery_points`** (read, B): the replica's recovery points by ID and time.
* **`replica_failover_unplanned`**, tier 3, `hyperv.destroy`, on the replica host B, operation
  `replica_failover_unplanned`. Parameters: `vmId`, `vmName`, `peerDeviceId` (the primary A), `recoveryPointId` (or
  empty for the latest), `startVm`, `opId`; and the acknowledgement `SPLIT-BRAIN <vmName>` in the request's acks
  (the F6 wording, because it is the same risk).
  * **The primary must be unreachable**, judged by the server, three ways, all required:
    1. A's agent has not been heard for 10 minutes (`primary_online` otherwise: "HV1 answers: use a planned failover,
       which loses nothing");
    2. the ADR-0117 coordinator dispatches a host-wide `replica_status` read of A and waits up to 20 seconds; **if that
       read succeeds, the failover is refused** (`primary_online`); only a read that cannot be taken lets it go on;
    3. the replica's own state is on the table's whitelist for this action (S9 names the states Hyper-V shows on a
       replica whose primary is down; anything else refuses `replica_state`).
  * vTPM: B must be able to open the VM's key protector (8.3).
  * Steps on B: `fail_over` (work task: `Start-VMFailover`, with `-VMRecoverySnapshot` when a point was chosen), then
    `start` (optional). Rollback of `fail_over` is wave 2's rollback `replica_undo_failover` as it is (it stops the
    work task, waits for a settled state under F4, then runs `Stop-VMFailover` from `failed_over_waiting_completion`).
    Wave 2's `replica_primary_live` check in its failover step (a replication that arrived after the failover began)
    is kept: here it refuses too. Safe state after `fail_over`: "The
    replica runs as the VM, from the recovery point you chose. Nothing is final: Roll back returns it to a waiting
    replica. Complete the failover once you have checked it."
* **`replica_failover_complete`**, tier 3, `hyperv.destroy`, typed VM name: `Complete-VMFailover`. Table row: replica,
  `failed_over_waiting_completion`. It cannot be undone (the other recovery points are removed); the dialog says so.
* **When A comes back**, its copy may start by its own automatic start action. The watcher compares fresh reads: the
  same VM ID running on two hosts, or running as primary on A while B has failed it over, raises
  **`hyperv_replica_split_brain`** (critical, on both hosts) and a banner on both with "Turn off the copy on A"
  (wave 1's `vm_turn_off`, tier 3). Nothing is turned off automatically.
* **Protecting it again** is wave 2's `replica_reverse` with `switchOver=false` from B, once A is ready to receive
  (its readiness checks already exist). S9 proves the sequence on HV1 and HV2.

This widens ADR-0117's exception: one more operation has a server read on its critical path, with the opposite
meaning (a successful read refuses). Nothing else changes in the server's model.

#### 6.3 Wave 2 follow-ups folded in

From the wave 2 proofs, still open: a rolled-back `replica_enable` leaves a placeholder on the replica host that
`replica_remove` refuses (table row replica, `waiting_for_initial_replication` for remove); a switch-over that dies after
`fail_over` needs two manual steps to recover (the console offers one "Recover" that runs the replica host's Roll back,
then the primary's cancel, each still its own audited request behind the existing gates); and ADR-0117's text must not
claim that the agent's own check alone prevents a split brain (the server's fresh read is the guard). These come first
in the plan (WP R0).

#### 6.4 vTPM and Replica

`replica_enable` of a VM with a vTPM is refused (`replica_tpm_unprotected`) unless the replica host can open its key
protector (8.3): otherwise the first failover would raise a VM that cannot start.

### 7. Failover clusters (`cluster` package)

The owner's decision: clustered moves are built in wave 3. Everything else about a clustered VM stays read-only
(ADR-0099's guard), but for the two changes of the amendment at the end of this section.

* **`cluster_status`** (read on any node, stored, fresh 1 minute): the cluster's name, its nodes (state: up, down,
  paused, joining; the EasyRMM device each maps to by name), its cluster shared volumes (ID, path, size, free, owner
  node, redirected or not), its VM roles (group ID, name, owner node, state, VM ID), whether a Cluster-Aware Updating
  run is in progress. Roles are addressed by group ID and VM ID, never by name.
* **`cluster_vm_move`**, tier 3, `hyperv.manage`, a pair: operation `cluster_move` on the role's owner node A, and
  `cluster_receive` on the target node B (one step, `await`: done when the role is owned by B and settled). Parameters:
  `groupId`, `vmId`, `vmName`, `peerDeviceId` (B), `type` (`live` or `quick`), `pairOpId`, `opId`.
  * Pre-checks: both nodes in the same cluster by their own reads (`not_same_cluster`); B up and not paused
    (`node_not_up`); B has an EasyRMM agent (`node_not_enrolled`: a node EasyRMM cannot hold is never a target); A
    owns the role now (`role_not_here`); no Cluster-Aware Updating run (`cau_running`); vTPM openable on B (8.3:
    on a cluster through the guardian copy, which changes the nodes and not the clustered VM; the per-VM grant is a
    change to the VM and stays refused on a clustered one); the encryption setting (2.5).
  * Step `move` (atomic, job `cluster`): starts the move through the cluster's CIM interface without waiting (S12), records
    the group ID as the job's key, and the runner watches the group's owner node and state. Done when B owns it and it
    is in the state it had (online for live). `onFail: end`.
  * Failure: a failed live migration leaves the role running on A (the cluster's guarantee). A failed quick migration
    can leave the role offline on A or B: the safe state says where, and **`cluster_role_start`** (tier 1,
    `hyperv.operate`, the cluster's own bring-online of the group by ID) recovers it.
* **`cluster_vm_move_storage`**, tier 2, `hyperv.manage`, kind `storage_move` on the owner node: the clustered VM's
  storage to a folder on a cluster shared volume of the same cluster (`Test-CsvPath`: under `C:\ClusterStorage\`, on a
  volume `cluster_status` lists; `csv_path_refused` otherwise). S12 proves that the storage-only migration through CIM
  on the owner node keeps the cluster's configuration resource right.
* `clustered_host` refusals of waves 1 and 2 stay for every other action. Leftovers on a cluster shared volume stay
  undeletable (1.5).
* Not in wave 3: draining or pausing a node, preferred owners, anti-affinity, adding a VM to a cluster or removing
  it, Storage Spaces Direct.

**As built (W3-8a: the read).**

* `cluster_status` reads with the FailoverClusters and ClusterAwareUpdating cmdlets and has a `state`: `ok`,
  `not_clustered`, `service_stopped` or `tools_missing`. The Cluster section shows on a node only.
* Unknown stays unknown: a volume that cannot be read has no sizes, an access the node cannot say is neither direct
  nor redirected, and a CAU state that cannot be read is null. The moves (W3-8b) must treat an unknown CAU state as
  a reason to refuse.
* The console maps a node to a computer of the organization by its host name, among computers the viewer may see; a
  name two computers share maps to neither. This is for showing only. The moves decide from each node's own read,
  never from a name.

**Amendment (2026-12-30): stop a role, and change an adapter's switch.** A proof on a real cluster needed a shell on a
node for two operator tasks, so the owner was asked: "Should I add 'stop a clustered VM' and 'change a clustered VM's
network switch' to the console, or leave clustered VMs read-only apart from moves?" He answered, verbatim: "yes you can
add it". Only these two were added. Every other change to a clustered VM stays refused (`clustered_vm`,
`clustered_host`).

* **Stop a role** is two actions on the role's owner node, addressed by group ID and VM ID and confirmed with the VM's
  name, so each is confirmed as the same stop of a VM that is not clustered: `cluster_role_stop` (`how`: `shutdown` or
  `save`; tier 2) and `cluster_role_turn_off` (tier 3, step-up). Both need `hyperv.operate`. The node stops the VM with
  the same Hyper-V calls as `vm_shutdown`, `vm_save` and `vm_turn_off`; the cluster sees it and takes the role offline
  on that node. This was chosen over the two cluster ways. Stopping the VM resource or the group uses the resource's
  `OfflineAction`, so a choice of how to stop would mean changing a cluster setting and putting it back, and
  `Stop-ClusterGroup` also unregisters the VM from every node (`role_stopped`), after which it cannot be read or moved.
  On the lab cluster the Hyper-V way left the configuration resource online, `OfflineAction` as it was and the VM
  registered; the cluster did not start the role again; and `cluster_role_start` brought it back (a saved VM resumed).
  Refused: `role_moving`, `role_offline`, `role_not_here`, `cau_running`, `cau_unknown`, `node_draining`,
  `no_integration`, `vm_state`, and by the server `vm_operation_open`. The answer is the safe state: the role's state and
  owner node and the VM's state, which the audit keeps.
* **Change the switch** is `vm_nic_set` with `switchId` (alone or with `clusterMonitored`) on the owner node. A VM can
  fail over to any node, so the server first looks, for each node the owner's `cluster_status` lists, for a computer of
  the organization whose own recent `cluster_status` says it is that node of that cluster, and for a switch of the same
  name in its recent `switch_list` (`switch_missing_on_node`; `cluster_switches_unknown` when a node has no read; both
  name the nodes). Only then does it give the node the name (`_clusterSwitch`), and the node changes a clustered VM's
  switch to no other (`cluster_switch_unchecked`). The node then refreshes the cluster's copy of the VM's
  configuration (`Update-ClusterVirtualMachineConfiguration`), which a failover uses; when that fails it puts the old
  switch back, refreshes again and answers `cluster_refresh_failed`. The console warns when "Protected network" is on
  and the chosen switch is not external, as a live migration would then be refused.

### 8. The vTPM guardian (`guardian` package)

#### 8.1 Where the keys live

* **Local guardian** (`Set-VMKeyProtector -NewLocalKeyProtector`, what wave 1's `vm_tpm_enable` and `vm_create`
  make): the host's `UntrustedGuardian` signing and encryption certificates, with private keys, in the host's
  `Shielded VM Local Certificates` machine store. The VM's key protector names its owner guardian and the guardians
  that may open it; the vTPM state itself is in the VM's `.vmgs` file, encrypted.
* **HGS**: the Host Guardian Service holds the keys and releases them to attested hosts. EasyRMM never touches them.
* **EasyRMM keeps no guardian key at rest**: not in the database, not in a job result beyond an encrypted envelope it
  cannot open (8.5), not in logs, and **not in the keystore**. The keystore was considered: it can unwrap what it holds,
  so a guardian in it would be a guardian the server can open, which is what the owner ruled out ("never stored at
  rest"). The keystore's existing role is unchanged.
* Consequence, said in the console: a VM whose key protector names only one host's guardian is lost with that host's
  certificates. The per-VM grant (8.4) to a second host is the protection, and the console recommends it for
  replicated VMs.

#### 8.2 Reads

* `vm_tpm_status` (read, A): the VM's vTPM on or off, its key protector's owner and guardians (each guardian's name and
  its signing and encryption certificate thumbprints; public data), and whether this host holds a private key for
  any of them.
* `host_guardians` (read, any host): the guardians on this host, which have private keys here, whether their keys are
  exportable, and the host's HGS client configuration (guarded or not, attestation status, key protection server).

#### 8.3 Can the destination open it?

The server answers from fresh reads of both hosts: the VM's key-protector guardians (from `vm_tpm_status` on the
source) against the guardians with private keys on the destination (`host_guardians`), or both hosts guarded by the
same HGS with attestation passed. No match: `tpm_destination_cannot_open`, with the two remedies in the console. The
destination's receive step checks again on the host with the thumbprints it was given.

#### 8.4 Per-VM grant (no private key moves)

`vm_tpm_grant_host`, tier 3, `hyperv.trust`, on the VM's host A, operation `tpm_grant`. Parameters: `vmId`, `vmName`,
`peerDeviceId` (B), `opId`. The server reads B's public guardian with `guardian_export_public` (a read on B:
`Export-HgsGuardian` of its `UntrustedGuardian`; public certificates only) and injects it as `_guardian` with B's
thumbprints as `_guardianThumbprints`; Sensitive in the audit (length and SHA-256 only).

| Step | What | onFail | Rollback |
|---|---|---|---|
| `import_guardian` | Refuses unless the metadata's thumbprints equal `_guardianThumbprints` (`guardian_mismatch`) and it holds no private key; `Import-HgsGuardian -AllowUntrustedRoot` under the name `EasyRMM <B> <opId8>` | end | removes that guardian if no key protector here names it |
| `grant` (atomic) | VM off (`vm_must_be_off`); A holds the owner's private signing key (`tpm_owner_missing`: `Grant-HgsKeyProtectorAccess` needs it); saves the current key protector bytes as a journal output; builds the new protector with B added; **checks that A is still a guardian of the new protector**; `Set-VMKeyProtector` | interrupt | sets the saved key protector back |

The VM must be off once (S6 confirms Hyper-V requires it). The key protector is never replaced by one that this host
cannot open. A clustered VM is refused (`clustered_vm`): its nodes get the guardian copy instead (8.5).

#### 8.5 Guardian copy (the owner's decision: Org Admin, step-up, same organization, PFX encrypted, never at rest)

For a VM that cannot be turned off, and for the nodes of a cluster (8.4). It copies A's whole guardian to B, so B can open **every** VM whose protector
names that guardian; the console says this in the confirmation. It is a pair:

1. `guardian_receive` on B (operation, tier 3, `hyperv.trust`): step `key` makes a one-time RSA-3072 key pair in B's
   machine key store, not exportable, named by the `opId` (rollback deletes it); its result is the public key. Step
   `await`: done when A's guardian certificates are in B's store with their private keys.
2. `guardian_send` on A (tier 3, `hyperv.trust`, no operation: it changes nothing on A): exports A's `UntrustedGuardian`
   signing and encryption certificates with private keys as a PFX under a random password, and encrypts PFX and
   password to B's one-time public key: AES-256-CBC with HMAC-SHA-256 over the ciphertext (encrypt, then MAC), both
   keys wrapped with RSA-OAEP-SHA-256 (`RSACng`). These are classes Windows PowerShell 5.1 has; it has no AES-GCM, and
   this needs no hand-written cipher (the CA backup's HPKE seal would put B's private key in script memory instead of
   a non-exportable key). The PFX exists only in memory. Its result is the envelope, kept 10 minutes and not stored
   (`Keep`, as `vm_screen`'s), audited as length and SHA-256. Refuses `guardian_not_exportable` when A's keys cannot
   be exported.
3. `guardian_import` on B (a control of B's receive, `hyperv.trust`): the server copies the envelope from A's result
   into the job as `_envelope` (it never passes through the browser) and clears it from A's result. B decrypts with the
   one-time key, imports the certificates from memory (`X509Certificate2Collection.Import` with the machine key set,
   never a file) **not exportable** (so B cannot pass A's guardian on), checks their thumbprints against A's
   `host_guardians` read (`guardian_mismatch`), and deletes the one-time key. B's `await` step is then done.

One typed confirmation (A's name) and one step-up cover the three requests, as for a move (1.2): the send is refused
unless its receive is waiting, and the import unless both exist and match.

The PFX is never written to a file on A, on the server or on B. What the server holds, for at most ten minutes, is
ciphertext it cannot open: the only private key is B's, not exportable, and deleted after use; an envelope not used in
time is cleared and the copy is started again. S6 checks that the envelope fits the 64 KiB result limit
(`MaxResultBytes`) and the parameter's length bound. The organization check is the server's: A and B in the caller's
organization, the caller an Org Admin there.

#### 8.6 Removal

`guardian_remove`, tier 3, `hyperv.trust`, on a host: removes a guardian that EasyRMM imported (by its thumbprints).
It refuses `guardian_in_use` while any VM on this host, registered or planned, has a key protector naming it. Nothing
removes a guardian automatically, because a VM that needs it would not start again.

#### 8.7 HGS and shielded VMs

EasyRMM does not manage HGS. With HGS, moving a VM needs no key handling: the destination must be attested by the
same HGS. The design, if the owner wants it (question 3): a shielded VM may be **moved** (live migration and cluster
moves only) when both hosts report `IsHostGuarded`, attestation `Passed` and the same key protection server; every
other change and the console stay refused. Without an HGS there is nothing to prove it on.

### 9. Permissions and audit

New permission **`hyperv.trust`**, held by Organization Administrators and the Super Administrator (the
`device.bitlocker.manage` precedent), Go only (no migration).

| Action | Tier | Permission | Operation kind |
|---|---|---|---|
| `host_trust_status`, `vm_tpm_status`, `host_guardians`, `guardian_export_public`, `cluster_status`, `replica_recovery_points` | 0 | view | — |
| `vm_migrate_check` | 0 | manage | — |
| `migration_configure` | 2 (device) | manage | — |
| `host_trust_grant` | 3 (device) | trust | — |
| `host_trust_revoke` | 2 (device) | trust | — |
| `vm_migrate_receive`, `vm_migrate` | 3 | manage | `migrate_receive`, `migrate_send` |
| `op_pair_end` | 1 | manage, or the system | control |
| `vm_move_storage` (`scope`), `vhd_move` | 2 | manage | `storage_move` |
| `vm_export_share` | 3 | manage | `write` |
| `vm_import` mode `copy` | 2 | manage | `import_copy` |
| `vm_tpm_grant_host` | 3 | trust | `tpm_grant` |
| `guardian_receive`, `guardian_send`, `guardian_import`, `guardian_remove` | 3 | trust | `guardian_receive` (others: none / control) |
| `replica_suspend`, `replica_resync` | 2 | manage | — |
| `replica_resume` | 1 | manage | — |
| `replica_failover_unplanned` | 3 + `SPLIT-BRAIN <vmName>` | destroy | `replica_failover_unplanned` |
| `replica_failover_complete` | 3 | destroy | — |
| `cluster_vm_move` (and its receive) | 3 | manage | `cluster_move`, `cluster_receive` |
| `cluster_vm_move_storage` | 2 | manage | `storage_move` |
| `cluster_role_start` | 1 | operate | — |
| `cluster_role_stop` | 2 | operate | — |
| `cluster_role_turn_off` | 3 | operate | — |

* Two-host actions need the permission at **both** hosts' sites, and both hosts in the caller's organization.
* **Audit**: every action writes the framework's two rows; every record's `hyperv.operation_recorded` and settle rows
  are written for each device of the record (`auditOp`), so both hosts carry them. Pairs add `pairOpId`. Trust grants
  record the peer's SID, the window and whether the member was added; the expiry task's removal is audited when the
  next `host_trust_status` read sees it (`hyperv.trust_expired`). Guardian actions record thumbprints only, never key
  material; the envelope is audited as its length and SHA-256. Forced and risk-acknowledged requests record the
  acknowledgement as ADR-0117's do.

### 10. UI flows

Everything is in the Hyper-V tab and its VM menus; each new area has its own folder, `index.ts` and `refusals.ts`, and
joins `areas.ts`. Dialogs use the shared `kit` with the VM's, host's or role's name as the typed subject. No "Read now"
buttons.

* **Move to another host...** (VM menu, `hyperv.manage`): a wizard.
  1. *Where*: the destination (hosts of the organization the caller can manage, as Replica's host picker), the folder
     on it (the shared folder browser on B), each adapter's switch on B.
  2. *Checks*, filled in as reads arrive: both online, same domain, trust (with **Trust A on B...** for an Org Admin,
     else "Ask an organization administrator"), migration enabled on both (with **Set up migration...**), encryption,
     space, Hyper-V's own compatibility list, the vTPM (with **Let B open this VM's TPM...** and **Copy A's guardian to
     B...**), open consoles, replication. The Move button stays disabled, with the reason, until all pass.
  3. *Confirm*: "web-01 moves from HV1 to HV2 while it runs. Its disks (120 GB) are copied first and it keeps running
     on HV1 until the last moment. If anything fails before then, it stays on HV1." The VM's name typed once; step-up.
  4. *Progress*: two lanes (HV2 ready, copying, handing over, done) from both records; **Cancel** until the handover,
     then "Hyper-V is handing the VM over; this cannot be canceled now".
  5. *Result*: moved (a link to the VM on HV2), not moved (where it is, from a fresh read, and HV2's leftovers), or
     unresolved (both hosts' last reads).
  If the browser closes after step 3, both hosts' Tasks show the pair, and a waiting receive offers **Move now** and
  **Cancel the move**.
* **Host, Migration** card (in the Host section): migration settings; trusts granted on this host with their expiry,
  **Trust a host...** and **Revoke** (Org Admin only); the warning when traffic is unencrypted.
* **Move storage...** (exists) gains "Configuration only"; the Disks card gains **Move disk...**.
* **Export...** gains "To a share on another computer" (tier 3, the share's computer chosen from the organization);
  **Import** gains "Copy from a share".
* **Replication** view gains Suspend, Resume and Resynchronize when the real state allows them; **Raise the replica
  (the primary is down)...** shows the risk in plain words, the primary's last contact, the recovery points, and asks
  for `SPLIT-BRAIN <vmName>`; then **Complete the failover...**. The split-brain banner appears on both hosts. The wave 2
  **Recover** button joins the stranded switch-over.
* **VM Security** card: "This VM's TPM can be opened on: HV1, HV2", with **Let another host open it...**; the host's
  **Guardians** card lists guardians, which EasyRMM imported, and **Remove** (refused while used).
* **Cluster** section on a cluster node: nodes, roles and volumes from `cluster_status`; a role's menu: **Move to
  another node...** (live or quick), **Move storage to a cluster volume...**, **Start**. Nodes without an agent are
  shown and are not targets.
* **Tasks** shows a pair's two halves linked ("Paired with HV2: receive web-01").
* Refusal codes each get a plain sentence and the next step; the Go test that every `Stop-With` code has a text
  covers the new packages.

### 11. What can be proven where

**Hosted CI (`windows-latest`, real Hyper-V on one host, `test-hyperv-helpers.ps1 -Backend real`):**

* local storage moves (`scope config`, `vhd_move`), their cancel and their leftovers;
* export to a share and import with copy, if a loopback share on the runner works as SYSTEM (S8); otherwise stand-ins;
* the per-VM TPM grant on one host, with a second guardian made by `New-HgsGuardian` standing in for B: the protector
  then names both, the VM still starts, Roll back restores the old protector;
* the guardian copy's cryptography and certificate import between two guardians on one host;
* the runner's handling of the new kinds: journals, safe states, Resume, Roll back, `op_pair_end`;
* Hyper-V's refusals we can make on one host (for example, a migration to a destination that does not answer).

**Stand-ins (`-Backend standin`, `standins.d/<area>.ps1`):** everything with two hosts or a cluster: the migration job's
phases and failures (copy failure, cancel before and after the handover, a lost job ID), `CheckVirtualSystemIsMigratable`
answers, the trust's AD lookup, Replica unplanned failover and completion, cluster reads, moves and their failures.
Stand-ins model what the spike and the proofs saw on real hosts, never the reverse.

**Go (unit and integration on `testdb`):** pair binding and order, the one-open-operation exemption, `op_pair_end`'s
server rules and the move verdict, `hyperv.trust` held only by Org Admins, permissions at both sites, audit on both
hosts, the `_registeredVmIds` addition, `peer_inventory_stale` for pairs, the unplanned failover's three gates and the
split-brain alert. **Web (vitest):** the wizards, Cancel's visibility, refusal texts.

**Only HV1 and HV2 can prove** (standalone, same domain, nested Server 2025):

* S1 to S11 (the spike, before building) and then the product: a shared-nothing move of a running, a saved and an off
  VM in both directions; trust grant, expiry, defer during a move, and SID mismatch;
* the encryption proof (S5) with a packet capture;
* export from HV1 to a share on HV2 and import with copy on HV2;
* the vTPM: a VM with a vTPM moved by each method, the guest's TPM endorsement key the same before and after;
* Replica: suspend, resume, resync, Error resume; unplanned failover with HV1 powered off, completion, the split-brain
  alert when HV1 returns, and protection again;
* the fault matrix of every operation: kill the agent (each host), kill the runner, block the server, restart the
  destination and the source at each stage, pull B's network, cancel at each stage.

**Only a cluster can prove** (the owner's lab: an iSCSI target on DC2, HV1 and HV2 as nodes, cluster addresses from
DHCP; non-cluster proofs first, then the cluster, then tear it down): `cluster_status`, live and quick moves of a role,
their cancel, a node restart during a move, the storage move to a cluster shared volume (S12), `cluster_role_start`
after a failed quick move, a vTPM role moved after the guardian copy to the other node.

**Not provable on the lab at all** (stated in the tab and the release notes as unproven): clusters of three or more
nodes, Storage Spaces Direct, RDMA and SMB Direct migration, Cluster-Aware Updating against our holds, HGS and shielded
VMs, Server 2016 to 2022 hosts and moves between versions, processor-compatibility refusals (both lab hosts have the
same processor), workgroup hosts, and timings of very large VMs.

### 12. New refusal codes (main ones)

| Area | Codes |
|---|---|
| Pairs | `receive_not_ready`, `receive_stale`, `pair_mismatch`, `vm_arrived`, `move_not_resumable`, `vm_session_open`, `not_same_domain` |
| Migration | `migration_disabled`, `migration_auth`, `migration_incompatible` (with Hyper-V's message numbers), `peer_not_trusted`, `unencrypted_migration_refused` |
| Trust | `trust_sid_mismatch`, `trust_not_domain`, `trust_in_use`, `trust_unavailable` |
| Share, import | `share_path_refused`, `share_not_in_org`, `share_unreachable`, `share_unencrypted`, `import_size_mismatch`, `vhd_invalid` |
| vTPM | `tpm_destination_cannot_open`, `tpm_owner_missing`, `guardian_mismatch`, `guardian_in_use`, `guardian_not_exportable`, `replica_tpm_unprotected` |
| Replica | `primary_online`, `recovery_point_missing` |
| Cluster | `not_same_cluster`, `node_not_up`, `node_not_enrolled`, `role_not_here`, `cau_running`, `csv_path_refused` |

Pre-journal codes join the server's `notStartedCodes`. Alerts: `hyperv_move_unresolved`, `hyperv_replica_split_brain`.

### 13. Out of scope

* Hyper-V over SMB (VMs running from a share), and moves into a scale-out file server (the owner: later).
* Certificate (HTTPS) Replica: the owner said it comes next; it needs a decision on which authority issues the hosts'
  certificates, so it gets its own ADR after this wave.
* Workgroup hosts: Hyper-V's live migration needs a domain, and a share reached as the computer account needs one too.
  The tab says so.
* Extended (third-site) replication, Replica Broker, node drain and pause, VM groups, SCVMM.
* Re-keying a VM to a new owner guardian.

## Questions for the owner

Answered by the owner on 2026-12-23: all three as recommended. The vTPM move offers the per-VM grant first and the
guardian copy as the fallback; the unplanned failover is built in wave 3 with its three gates; shielded VMs stay read
only.

1. **The vTPM default.** Your decision was the guardian copy. The per-VM grant (8.4) moves no private key and lets the
   destination open only that VM, but the VM must be off once. **Recommended:** offer both; the console suggests the
   grant first and the copy when the VM cannot be stopped. Your rules for the copy stay as you set them.
2. **Unplanned (disaster) failover.** Raising the replica when the primary host is dead was left out of wave 2 as a
   separate decision. **Recommended:** build it in wave 3 with the three gates of 6.2 (no agent contact for 10 minutes,
   the server's own read of the primary must fail, a whitelisted replica state), the `SPLIT-BRAIN <vmName>`
   acknowledgement, a separate irreversible Complete, and the split-brain alert.
3. **Shielded VMs.** ADR-0099 keeps them read-only and calls that guard "never relaxed". There is no HGS to prove a move
   on. **Recommended:** keep them read-only in wave 3; 8.7 keeps the design for when an HGS lab exists.

(If the spike shows that a move started as SYSTEM needs more than Hyper-V Administrators, that comes back to you
before anything is built, as you asked.)

## Consequences

* Four new packages (`trust`, `migrate`, `guardian`, `cluster`) and additions to `transfer` and `replica`: about 30
  actions, a new `ops` control, a new permission, two alert kinds.
* Every two-host move now holds both hosts on the host as well as on the server.
* A move takes two records; Tasks on both hosts show them linked.
* An organization that refuses unencrypted traffic cannot live migrate until S5 proves the SMB path.
* A trust grant is a real, time-limited security change on a customer's host, made only by an Org Admin and undone by
  the host itself.
* The guardian copy widens what the destination can open to every VM of the source's guardian; the grant does not.

## Alternatives considered

* **One operation on the source only, with the server holding the destination.** Rejected: the destination's host-side
  hold would have no journal entry and the runner prunes such holds; the destination's partial files would be in no
  journal, so Leftovers on the destination could not find them.
* **The server runs the whole move as one orchestrated sequence.** Rejected: it puts the server in the runner loop for
  state-changing steps (ADR-0099, ADR-0117), and the wave 2 two-request pattern is already proven on real hosts.
* **The send waits on the host for the destination** (its first step probing `CheckVirtualSystemIsMigratable` until it
  answers). Rejected: the destination's hold and folder could still be missing when the probe first passes.
* **CredSSP**, **constrained delegation by default**, **a stored service account**: section 2.2.
* **The guardian in the keystore.** Rejected: 8.1.
* **SHA-256 of every exported file.** Rejected for now: section 5.
* **Canceling a migration whenever Hyper-V accepts it.** Kept only as the backstop: the console stops offering Cancel at
  the handover so an operator never races Hyper-V's commit.

## Spike items (to prove on HV1 and HV2 before building)

S1 a SYSTEM-started shared-nothing migration with only Hyper-V Administrators membership (and whether the other
direction's membership is also needed); S2 the migration job's signal for the handover, and a cancel after it;
S3 `CheckVirtualSystemIsMigratable`'s answers, including a missing trust; S4 the migration listener's firewall rule
name; S5 whether migration over SMB with encryption required carries no clear memory (packet capture); S6
`Set-VMKeyProtector` with a granted protector (VM off), a moved vTPM VM starting with the same endorsement key, the
exportability of the local guardian's keys, the guardian envelope's size, and reading the protector of a planned VM;
S7 a SYSTEM BITS job from a UNC source, across a restart; S8 `ExportSystemDefinition` to a UNC path as SYSTEM, and a
loopback share on a hosted runner; S9 the replica's states with the primary powered off, `Start-VMFailover
-VMRecoverySnapshot`, completion, and protecting it again; S10 what the destination shows during an incoming move
(folder growth); S11 what Hyper-V leaves on the source after a move. S12 (cluster lab) the cluster's call to start a move
without waiting and to cancel it, and the storage-only migration of a clustered VM.

## As built: the wave 2 follow-ups and suspend, resume, resynchronize (R0, W3-7a)

* **`replica_resume` is tier 1**, so the console sends it with no confirmation. It, `replica_suspend` and
  `replica_resync` are gated like `replica_remove`.
* **`replica_recovery_points`** lists the replica's checkpoints of the three Replica types, newest first, at most 100,
  and nothing for a virtual machine that is not a replica. The console shows them on the replica's Replication view.
* **Recover** is offered in Tasks for a `replica_reverse` record that is `interrupted`, whose `fail_over` step began
  and whose `reverse` step is not done. The console sends `op_rollback` to the replica host, waits until the record is
  `rolled_back`, and only then sends the primary's cancel. A roll back that does not finish cancels nothing; a
  refused cancel can be sent again alone. The operator types the virtual machine's name once.
* The console sent an operation ID with `replica_remove` and `replica_failover_test`, which take none, so the server
  refused both. Fixed with this package.
* Not proven on a real host: that `Suspend-VMReplication` and `Resume-VMReplication` take the piped replication
  object, the states they leave, what `-Resynchronize` needs, and the checkpoint types of recovery points.

## Amendments from the spike: W3-2

What the trust and migration package does where sections 2.3 and 2.4 did not say, or where the spike says otherwise.

**Migration settings (S1, S4)**

* Turning migration on also enables two firewall rules by their internal names: `FPS-SMB-In-TCP`, which is off on a
  default host and without which every move fails with "network path was not found" (S1), and the listener rule
  `VIRT-MIGL-In-TCP-NoScope` (S4). A host without one of them is refused (`migration_firewall_missing`).
* The first time EasyRMM turns migration on it records what the host had (enabled, authentication, performance option,
  maximum, networks, the two rules, SMB encryption) in `HKLM:\SOFTWARE\EasyRMM\HyperV\Migration`. Turning migration
  off puts that record back and removes it, so the SMB rule is off again only if it was off before. With no record,
  off only disables migration. A change that fails part way puts back what was there before the change.
* `requireSmbEncryption` is optional and sets the SMB server's encryption requirement. It is a server-wide setting:
  the console says that it applies to every share on the host.
* Refused while any Hyper-V hold is live (`migration_busy`), and turning migration on is refused on a computer that is
  in no domain (`trust_not_domain`).

**Host trust**

* The server takes the other host's name, SID and domain from that host's own stored `host_trust_status`, at most ten
  minutes old (`trust_peer_unread` otherwise), and adds them as a parameter a client cannot send. The granting host
  asks its own Active Directory for the computer of that name and compares the SID.
* Further refusals: a domain controller (`trust_domain_controller`, where the group is the whole domain's), another
  domain (`not_same_domain`), a directory that does not answer (`trust_ad_unreadable`), and a grant that is no longer
  there (`trust_gone`).
* Order of a grant: write the record, arm the task and run it once while there is nothing to remove, then add the
  member. A failure after the record removes the record and the task.
* A second grant for the same account extends the first and keeps the later of the two deadlines.
* The task runs at start-up and at the deadline, then every 15 minutes until the grant is gone. The pinned script sits
  in `%ProgramFiles%\EasyRMM\Trust`, not in the runner's folder, and the runner's own clean-up keeps its files while
  any grant record exists: removing them would leave the member in the group for good.
* `host_trust_status` is also read hourly, so that an expiry is audited (`hyperv.trust_expired`, on both hosts, once)
  without anyone opening the tab. Requests are audited on both hosts (`hyperv.trust_grant_requested`,
  `hyperv.trust_revoke_requested`).
* A trust in a computer that has since been removed from EasyRMM can still be revoked.
* An expiry that waits for a hold waits for any hold on the host, not only for a move's, as section 2.3 says. An
  unrelated long operation therefore extends a trust past its time; the console shows it as waiting.

## Amendments from the spike: W3-6a

What W3-6a (the TPM reads, the per-VM grant and the destination check) built differently from section 8, because the
spike's S6 and the package's own lab runs on HV1 and HV2 found more, or because the section left a detail open and the
safer choice was taken. Where this list and section 8 differ, this list holds.

* **Hyper-V gives a key protector new bytes every time the VM starts** (the guardians it names stay the same). S6's
  "setting the saved bytes back restores the protector byte for byte" holds only while the VM has not started since
  the grant: the lab set the pre-grant bytes back on a VM that had run with the granted protector, and its TPM could
  no longer be opened (0xC000A002). So the `grant` step's rollback, `restore_protector`, puts the saved bytes back
  only when the current protector is byte for byte the one the grant wrote. Otherwise it refuses `protector_changed`
  and changes nothing: the entry stays `interrupted`, both hosts can still open the TPM, and the operator closes it.
  The console's grant dialog says Roll back is exact only until the VM starts again.
* **A third step, `start`** (optional, `startVm`, on by default in the console): after the grant, the VM is started on
  this host, which proves this host still opens its TPM. Its failure leaves the entry `interrupted` with the safe state
  `tpm_grant.granted_off` (granted, the VM off), from which Resume starts it and Roll back puts the old protector back.
* **Off only.** Hyper-V refuses `Set-VMKeyProtector` on a running VM and on a saved one; the grant refuses both
  (`vm_must_be_off`) before anything is written, and the `grant` step checks again.
* **Where the saved protector is kept.** The pre-grant bytes go into the operation's own journal key as a value
  (`protector`, base64) beside `entry`, not into the entry's outputs, so `op_status` stays small; the entry keeps their
  length and SHA-256. They go when the entry goes.
* **The imported guardian.** Section 8.4's rollback removed the imported guardian "if no key protector here names
  it". That would read the key protector of every VM on the host, VMs the operation is not about. S6 found the
  imported (public) guardian is not needed for any VM to start: a protector carries the certificates itself. So
  `remove_guardian` removes only the guardian this operation imported, by its name and thumbprints, and only when no
  other open or succeeded `tpm_grant` entry on the host uses it. A grant for a host whose guardian is already here
  skips `import_guardian` and uses that guardian (`skipped`, so Roll back never removes it). The name is
  `EasyRMM <host> <opId8>`; the server makes it, the host checks its pattern.
* **The other host is read, not held.** The grant changes nothing on B. B is not a peer of the record (no hold, no
  change block); the record's audit row names B and carries the guardian's thumbprints, length and SHA-256. The server
  checks that the caller may act at B's site, and refuses unless B's `guardian_export_public` and `host_guardians` are
  both from the last ten minutes (`guardian_not_read`) and the exported guardian is B's own local guardian with both
  keys there (`guardian_mismatch`).
* **`guardian_export_public`** writes the export to a file in EasyRMM's own runner folder (the cmdlet takes only a
  path), reads it back, checks its thumbprints and deletes the file. Its metadata is parsed with DTDs off and checked
  to hold certificates without private keys. It refuses `guardian_missing` when the host has no local guardian (no VM
  of it ever had a TPM): it does not make one.
* **More refusals before anything is written:** `guardian_unavailable` (no Host Guardian client), `tpm_off`,
  `protector_unreadable`, `already_granted`, and `guardian_mismatch` also when the guardian names a key this host holds
  (it would not be another host's). Shielded and clustered VMs are refused as for every change.
* **`vm_tpm_status` is per VM** (`{vmId}`), and says whether the VM needs a protector at all (TPM on, state
  encryption, shielded): a VM that needs none can go anywhere. A key protector holds its guardians' certificates, not
  their names, so its owner and guardians come without a name; they are matched with `host_guardians` by both
  thumbprints. A host where no TPM was ever turned on has no local guardian (Hyper-V makes `UntrustedGuardian` with the
  first local key protector) and may have no guardian store: `host_guardians` lists none, and the export refuses
  `guardian_missing`.
* **The destination check (8.3) is EasyRMM's own** (S3: Hyper-V's migratable check passes and the move fails at about
  4 %). The server decides from stored reads only, each at most ten minutes old: the VM's `vm_tpm_status` on the
  source, the destination's `host_guardians`, and, when the destination has its own copy of the VM (a replica), its
  `vm_tpm_status` there, which decides first. It opens when the destination holds the encryption key of the owner or of
  a guardian of the protector, or both hosts are guarded by the same HGS with attestation passed. A missing or old
  read, an unreadable protector or a truncated guardian list refuses `tpm_state_unknown`; the server never assumes. The
  console keeps the reads fresh while the dialog is open. Wired into Replica enable (`replica_tpm_unprotected`), the
  planned failover (not its cancel) and the reverse's switch-over (`tpm_destination_cannot_open`); W3-3 migrate,
  W3-7b unplanned failover and W3-8b cluster move call the same `hyperv.Service.RequireTPMOpenable`. A test failover
  moves nothing and is not checked. An import (`vm_import`) is of files on the host itself; its check reads the
  planned VM (S6) and is W3-5's.
* **The console.** The VM's Settings view has a Security card: who can open the TPM (this host, and each other host by
  the name of the guardian the grant added), a warning when only this host can, and Let another host open it
  (`hyperv.trust`). The Replica dialogs warn before Confirm when the other host cannot open it.
* **Not built here:** removing another host's access (`Revoke-HgsKeyProtectorAccess`, tried once in the lab) and
  `guardian_remove` (8.6).

## Amendments from the spike: W3-5

As built. Where this differs from section 5, this is what the code does.

* **A SHA-256, not only sizes.** The spike's BITS job from a share compared the length only (S7). The export's
  `manifest` step (a work task, between `job` and `promote`) reads every file back from the share and writes its size
  and SHA-256 into `easyrmm-export.json`; the copy's `verify` compares both (`import_hash_mismatch`) and then runs
  `Test-VHD`. This replaces "Sizes and `Test-VHD`, not a SHA-256". The files are read in 4 MB blocks: in a runner
  work task on the lab hosts `Get-FileHash` took over 16 minutes for a 4 GB disk, the block read under 2 minutes.
  Measured later (2026-12-27): most of that was the task's priority. Task Scheduler's default, 7, gives below-normal
  CPU, low disk and low memory priority. Host tasks are now registered with priority 4 (hostrun's
  `Register-HostRunTask`), and an image download is checked with the same block read. A 4 GB file on a lab host:
  `Get-FileHash` 1139 s at priority 7 and 130 s at 4; the block read 129 s and 39 to 46 s.
* **The copy is kept in its own folder.** The import of the copy gives the machine the final folder for its
  configuration, checkpoints and paging file, as an import in place does (ADR-0099, `realize`).
* **The manifest is required to import with a copy** (`import_no_manifest`, `share_manifest_invalid`): only files it
  names are copied, so an export made by anything else is imported by copying it to the host and using the import in
  place.
* **Steps.** `copy` (rollback `delete_copy`), `complete`, `verify`, `promote`, `define`, `check_disks`, `adapters`,
  `realize`; every step interrupts on failure, `define` to `realize` included (wave 1's `define` ends the operation,
  which would leave the copy behind with no Roll back).
* **Roll back of the export** (`delete_share_staged`) deletes only inside its own `.easyrmm-partial-<opId8>` folder:
  only files of an export's types and the manifest, never through a link (any link in the folder refuses the whole
  roll back), never a file named for another virtual machine than the manifest's; folders only when empty.
* **Roll back of the copy** deletes only the manifest's files, under its own staging or final folder, and nothing if a
  virtual machine, a checkpoint or a planned system uses one of them. The files carry the source machine's ID, so the
  registered-ID list is not used for them.
* **Encryption.** The host reads `Get-SmbConnection` for the share; a plain or unknown answer is `share_unencrypted`
  unless the organization allows unencrypted Hyper-V replica and migration traffic.
* **The share's computer** has no record hold and is not a pair: the request is audited on it as
  `hyperv.share_access`. A full name in the path is accepted only when that computer reported it; otherwise the short
  name. A loopback path authenticates as SYSTEM, not as the computer account.
* **Cancel** of the copy's BITS job is `job_cancel` with the record's job ID; the record is then interrupted and can be
  resumed or rolled back.
* **Not done:** no free-space check on the share; the export omits checkpoints, as wave 1's export does;
  `import_check`'s vTPM report is not part of this package.

## Amendments from the spike: W3-3

As built (W3-3a host side, W3-3b server and console), and proven on HV1 and HV2 as SYSTEM. Where this differs from
section 3, this is what the code does. Where section 3 left a detail open, the safer choice was taken; each is marked
"(safer)".

* **No network remap.** Hyper-V connects each adapter on B to the switch of the same name; a remap through
  `NewResourceSettingData` for the port gave 32773 on the lab. `networks` stays B's switch IDs (so B names the switch it
  checked, never a name typed by a person); the receive's `folder` step resolves each ID to its name and records it as
  a `switch` output (not a leftover). The send refuses `switch_missing` unless every connected adapter's switch name is
  one B recorded, so A never looks a switch up by a name it was sent. `_networkNames` is replaced by `_receive`.
* **`_destination` is injected**, not sent: there is no `destinationServer` parameter. The server reads B's own
  `host_trust_status` (computer name and domain, ten minutes at most) and injects `<name>.<domain>` into the check and
  both halves; without that read the request is refused `migration_state_unknown`.
* **`_receive`** (server-only, the send) carries what B recorded: its folder, its switches, and the bytes it reserved.
  A refuses `insufficient_space` when the VM's bytes are more than B reserved (Hyper-V does not check B's space, S3),
  and `receive_not_ready` when B has not recorded its folder yet. `vmName` is bound in the pair as well as `vmId` and
  `path`, so the folder A moves into is the one B made.
* **Size** is the disk chain's file sizes plus the VM's memory (always counted, whatever its state: a saved VM's state
  file and a running VM's memory both land on B) plus 256 MB (safer).
* **The transport is A's**: `TransportType` 32768 when the host's performance option is SMB, else 5, with compression
  only for Compression (S1, the binding finding).
* **Encryption on the hosts too.** When the organization refuses unencrypted traffic the server requires both hosts'
  `hyperv.status` to show SMB and B's `host_trust_status` to show SMB encryption, and injects `_requireEncryption`;
  each half then checks its own host again (`unencrypted_migration_refused`). An organization that allows it gets the
  warning in both audit rows.
* **Checks of both hosts on both halves.** Same domain (`not_same_domain`), the encryption rule, an open console of
  the VM through A (`vm_session_open`, naming who), replication seen on A (`replication_enabled`), and the vTPM through
  `RequireTPMOpenable` (`tpm_destination_cannot_open`, `tpm_state_unknown`). The receive's `tpmGuardians` parameter is
  not built: the server's check on both halves and Hyper-V's own failure (at about 4 %, S3) are the net. Trust and
  migration settings are checked on the hosts only (nested groups make a server-side membership check wrong):
  `peer_not_trusted`, `migration_disabled`, `migration_auth`, `migration_unreachable` (TCP 6600) and
  `migration_smb_blocked` (TCP 445, tested by the check and the send themselves, since Hyper-V's check passes without
  it).
* **`vm_migrate_check`** is gated (the other host in the organization, with the permission at its site) and answers
  the VM's disks, adapters, size, the host's migration settings, the two ports, Hyper-V's own check (its message IDs)
  and `problems` with a refusal code each; `ready` only when there is none.
* **Receive steps.** `folder`, `await`, then `keep` (marks the folder promoted, so a finished receive lists nothing).
  The folder must not exist or must be empty (`exists`); a drive root and a cluster volume are refused
  (`path_refused`, `csv_path_refused`); a VM with this ID already here or planned is `vm_here`.
* **The await step reads WMI, not `Get-VM`.** In the runner's long-lived process `Get-VM` kept returning the object it
  first read, and a receive never saw the VM arrive. `Test-VmRegisteredHere` and `Test-VmHereOrPlanned` (hvlib) read
  `Msvm_ComputerSystem`, its realized settings' configuration root and `Msvm_PlannedComputerSystem` instead: done when
  the VM is registered, settled (no status of 32768 or more) and in the receive's folder.
* **The hold stays live through the memory phase.** Folder growth stops while memory is copied; the await step reports
  `alive` while a VM with this ID exists here, registered or planned, and the runner then renews the progress time once
  a minute without new bytes.
* **Send steps.** `move`, then `note_folder`: the folder the VM leaves on A is written down as a leftover only after
  the move (safer: a canceled or failed move leaves the VM in it). After a move only empty folder trees are left (S11);
  Leftovers deletes them.
* **Cancel** is offered only while A's record shows the VM present in the state it started in (`startState`, read at
  the start; `vmNow`, read at each `op_status`): live 2, saved 6, off 3. Whether it worked is read from both hosts'
  records and the server's verdict, never from the cancel's answer (S2: it answers 4096 either way and `Cancellable` is
  always true). Lab: canceled at 64 % with the VM still running on A, A's record `canceled`, B released; a cancel at
  the handover answered `finished_first` and the move completed.
* **Resume.** A runner that stops leaves the entry running until the next runner start marks it `interrupted`
  (`runner_stopped`); Resume then attaches to the recorded job while Hyper-V still runs it (lab: an 8 GB move resumed at
  6 % and completed), finds the move done when the VM has left A, and otherwise looks for the job by the lost-ID rule;
  with none it is `move_not_resumable` (a step's own refusal: its message is the sentence Tasks shows).
* **Console.** Move to another host... (VM menu, `hyperv.manage`, tier 3, not for a clustered or incomplete VM): the
  destination, its folder, the checks as reads arrive (online, domain, migration with Kerberos, encryption, space, each
  adapter's switch by name on B, the vTPM, Hyper-V's own check, with Trust A on B... for who holds `hyperv.trust`), the
  VM's name typed once, then both records side by side with Cancel until the handover and the verdict. Tasks shows
  "Paired with <host>: receive/send <vm>", and a waiting receive offers Move now (the send on A, bound to it) and
  Cancel the move (`op_pair_end`).
* **Not proven in the lab:** SMB blocked on its own (only W3-2's `migration_configure` may change the firewall, and it
  opens both rules together; proven with migration off, when B answered on neither port); HV1 kept answering on 445
  with its SMB rule off (another rule allows it), so `migration_smb_blocked` was seen on HV2 only. A host restart during
  a move, and B restarting after the handover, were not run.

## Amendments from the spike: W3-6b

What W3-6b (the guardian copy, section 8.5, and `guardian_remove`, section 8.6) built differently from those sections,
because the package's lab runs on HV1 and HV2 found more, or because the section left a detail open and the safer choice
was taken. Where this list and sections 8.5 and 8.6 differ, this list holds.

* **The guardian is named by its thumbprints, not by `UntrustedGuardian`.** The receive carries the guardian's two
  thumbprints; the server takes them from A's fresh `host_guardians` read and requires the guardian there with both
  private keys, exportable (`guardian_not_exportable`), and B's fresh read showing the Host Guardian client without those
  keys (`guardian_here`); both reads at most ten minutes old (`guardian_not_read`). The send copies that guardian. The
  console offers a host's own guardians (keys here, not a copy): in the Security card the guardian that owns the VM's
  TPM, normally `UntrustedGuardian`.
* **The receive has three steps**: `key` (atomic; makes the one-time key, RSA 3072, machine key, export policy none,
  decryption only, named `EasyRMM-guardian-receive-<opId>`, and writes its public half and key ID, the SHA-256 of the
  modulus, as an output of kind `key`; Roll back deletes it), `await` (done when the guardian is here with both keys),
  and `forget_key` (deletes the key if the import could not). A release (`op_pair_end`) or a close (`op_close`) of the
  entry deletes the key too (`Remove-OpEntryKeys` in the ops library), so the key never outlives the receive. A second
  open copy of the same guardian to the same host is refused (`guardian_copy_open`).
* **The record.** B's receive record names A as its peer, so the copy is listed, held and audited on both hosts. The
  send has no record: it changes nothing on A; it is audited on both hosts (`hyperv.guardian_send_requested`, then
  `hyperv.guardian_sent` with the key ID, the thumbprints and the envelope's length and SHA-256). The send is refused
  unless the receive waits at `await` with its key, by a journal read of the last two minutes (`receive_not_ready`),
  younger than an hour (`receive_stale`), for the same guardian (`pair_mismatch`); the server injects the receive's
  public key as `_receiveKey`. `hyperv.trust` is checked at both sites for every request.
* **The envelope** (big-endian): `ERGC`, version 1, key ID (32 bytes), signing and encryption thumbprints (20 bytes
  each), the wrapped key's length (always 384) and the RSA-OAEP-SHA-256 wrap of a fresh AES-256 key and a fresh
  HMAC-SHA-256 key, the IV, the ciphertext's length and the AES-256-CBC ciphertext of the PKCS#12 password and blob,
  then an HMAC-SHA-256 over **everything before it** (section 8.5 said over the ciphertext: the header is covered too, so
  a changed thumbprint or key ID fails). The import checks the header's thumbprints against the receive's, then the MAC
  in constant time, and only then decrypts. The PKCS#12 blob is made in memory (`X509Certificate2Collection.Export`)
  under a random password that travels inside the ciphertext; no file is written on either host.
* **The envelope reaches B as a job secret, not as `_envelope`.** The import's job carries it as the sealed secret
  `envelope` (the existing `winmod_job_secrets`: sealed at rest, delivered once in the signed parameters, deleted at
  delivery), so it is never in a job's stored parameters. The send's result keeps it for the import only: the result's
  `envelope` field is withheld from every read of the result (`winmod.Action.Withheld`) and never audited. "Clears it
  from A's result" is a delete of that result row (the runtime role cannot update stored results): when B's import
  answers, when the receive ends, and by the watcher ten minutes after the send. An import with no such result is
  refused `envelope_missing`; one whose length, SHA-256, key ID or thumbprints differ from the receive's,
  `guardian_mismatch`.
* **The import runs under the journal's lock** for its whole length, so a release cannot end the receive half way. It
  refuses unless the entry waits at `await` in that epoch (`copy_not_waiting`, `stale_request`), the key is there
  (`key_missing`) and the envelope opens (`envelope_invalid`: not an envelope, made for another key, or the MAC fails).
  It imports the two certificates into the machine key set without the exportable flag, checks there are exactly two,
  each with its private key, and that each key's export policy is none (otherwise it removes them,
  `guardian_mismatch`), adds them to `Shielded VM Local Certificates`, names the guardian `EasyRMM <A> <opId8>`
  (`New-HgsGuardian` with the thumbprints), and deletes the one-time key. The thumbprint check against A's read is the
  server's (the receive's bound thumbprints); the host checks against the receive's own.
* **Removal** (8.6) removes only a guardian whose name starts `EasyRMM ` (`guardian_not_imported` otherwise), so a host's
  own guardian is never removed. In use (`guardian_in_use`, naming the VM) means a registered or planned VM's key
  protector names it, or a protector cannot be read, or an open grant or receive entry uses it: EasyRMM does not
  remove what it cannot prove unused. A VM that never had a key protector (Hyper-V returns a four-byte placeholder) is
  skipped. Each certificate is deleted with its key unless another guardian names it.
* **Cancel.** A person may release a guardian receive at any time before the import (`op_pair_end`; there is no send
  record to wait for); the server does not release one on its own. The console releases it when a later request of
  the copy fails, and Tasks offers Cancel the copy while one waits.
* **The console.** A host's Overview has a Guardians card: each guardian, whether its keys are here, Copy to another
  host for the host's own exportable guardians, and Remove for the ones EasyRMM added. The VM's Security card offers
  Copy this host's guardian, also on a clustered VM (where the grant stays refused), and the grant dialog offers it
  for a VM that is not off. One typed name, A's, confirms the three requests; each is tier 3 on its own.
* **Proof.** The lab proved the copy with a guardian made for it on HV1 (`New-HgsGuardian -GenerateCertificates`),
  not HV1's own: sent to HV2, imported not exportable, the one-time key gone, and a copy of a VM it protects opened on
  HV2 (`vm_tpm_status` there said `hostCanOpen`, and the VM started). The plan's live move of a running vTPM VM with the
  same endorsement key waits for W3-3.

## Amendments from the spike: W3-8b

There is no cluster in the lab, so nothing below was run against one. It is built from Microsoft's documented
FailoverClusters cmdlets and classes and proven on stand-ins. The points under "To confirm in P2 (S12)" come first in
P2, and whatever they contradict is fixed before the proofs.

**Decided while building** (the safer choice where section 7 was silent):

* The receive is its own action, `cluster_vm_receive`. It records the names of the node's virtual switches, and the
  move refuses `switch_missing` when the target lacks one the machine uses: a quick migration would otherwise start it
  without that network.
* The move is `Move-ClusterVirtualMachineRole -InputObject <role> -Node <B> -MigrationType Live|Quick -Wait 0`, not a
  raw CIM call. The `cluster` job is read from the role's owner and state, with Hyper-V's migration job for the
  percentage. A role that does not move is not called failed before 30 seconds after it was seen moving, or 180 seconds
  when it never was. A cluster that does not answer decides nothing.
* The receive is done when this node owns the role online (or offline, for an offline role). A role left offline or
  failed here for 120 seconds also counts as arrived: it is for `cluster_role_start`, not for waiting.
* A resumed move only attaches to a migration still under way; it never asks the cluster a second time
  (`move_not_resumable`).
* Cancel is offered for a live migration only, while the source still shows the machine in its start state (W3-3's
  rule). A quick migration is not canceled half-way (`not_cancellable`).
* The verdict of a role's move comes from fresh reads of both nodes when either record did not succeed: B lists the
  machine and A does not is moved; the reverse is not moved; anything else is unresolved. A receive that is still open
  on a node that does not list the machine is released on an unresolved verdict too.
* A Cluster-Aware Updating state that cannot be read refuses (`cau_unknown`). The storage move is refused during a run
  as well.
* While the organization refuses unencrypted traffic, a cluster move is refused (`unencrypted_migration_refused`)
  unless it is shown to be encrypted (section 2.5; see "What a real two-node cluster showed" below).
* The server's own refusals are `cluster_state_unknown` (no read of both nodes from the last ten minutes),
  `not_same_cluster`, `node_not_up`, `node_not_enrolled`, `role_not_here`, `cau_running`, `cau_unknown`, `vm_state`,
  and `vm_operation_open` for a record on the machine that is open on any computer of the organization.
  `cluster_role_start` is refused while such a record is open.
* The storage move lives in the cluster package and runs the transfer package's `storage_move` steps, with the
  volume's own path rules (its mount point is a reparse point, which the common path guard refuses), its free space
  read from the cluster, a reservation keyed by the volume's folder, and one more step,
  `Update-ClusterVirtualMachineConfiguration -VMId`. It can be canceled like any storage move.
* The console starts a move from the Cluster section of the node that owns the role. A node is offered only when
  exactly one computer with its name runs the agent.

**To confirm in P2 (S12).** For each, check on a real two-node cluster, as SYSTEM through the agent:

1. SYSTEM on a node can run `Get-Cluster`, `Get-ClusterNode`, `Get-ClusterGroup`, `Get-ClusterResource`,
   `Get-ClusterParameter`, `Get-ClusterSharedVolume`, `Move-ClusterVirtualMachineRole`, `Start-ClusterGroup` and
   `Get-CauRun` without CredSSP. `Get-Cluster` returns an `Id`, the same on both nodes.
2. What `Get-CauRun` returns, or throws, on a cluster with no CAU clustered role and no run. If it always throws there,
   every move is refused as `cau_unknown`. Then what it returns during a run.
3. `Move-ClusterVirtualMachineRole -Wait 0` returns at once, `-InputObject` takes the group, and `-MigrationType Quick`
   performs a quick migration (the documentation also describes `Move-ClusterGroup` with `OfflineAction` for it).
4. `Get-ClusterGroup`'s `State` and `OwnerNode` during a live and a quick migration (expected `Pending`), when the
   owner changes, and that the 30, 180 and 120 second limits are long enough.
5. A live migration started by the cluster creates an `Msvm_MigrationJob` on the source with a `PercentComplete`, and
   the source machine's `EnabledState` goes from 2 to 4 at the handover, as between two hosts (S2).
6. `-Cancel` during a live migration: what it answers, the role's state and owner afterwards, and that the runner ends
   the move as canceled.
7. A failed quick migration (for example with a virtual switch removed on B): where the role is left, in which state,
   and that `Start-ClusterGroup` brings it online. A live migration that fails (processor incompatibility, a node that
   is not a possible owner) leaves the machine running on A.
8. The node that does not own a clustered machine does not list it in `Get-VM`. The verdict relies on it.
9. A storage-only migration on the owner node keeps the role online and the configuration resource right, and
   `Update-ClusterVirtualMachineConfiguration -VMId` succeeds.
10. A cluster shared volume's `SharedVolumeInfo` gives `FriendlyVolumeName` and `Partition.Size` and `FreeSpace`, and
    the reparse point is the volume's folder only.
11. A packet capture of a live migration between the nodes: whether the machine's memory crosses the wire encrypted,
    and which cluster and Hyper-V settings decide it. Until this passes, the refusal for organizations that refuse
    unencrypted traffic stays.
12. A clustered vTPM machine moves to a node that received the guardian by the guardian copy.

### What a real two-node cluster showed (P2)

The points above were checked on a lab cluster of two Server 2025 nodes, as SYSTEM. 1, 3 to 6, 9, 10 and 12 held. What
did not, and what changed:

* **A start that fails is not an error of `Start-ClusterGroup`** (point 7): it returned in under two seconds with the
  role Failed. `cluster_role_start` now watches the role (up to a minute more) and answers `role_start_failed`, with the
  reason from the node's event log, or `role_start_pending`.
* **A protected network on an internal switch refuses a live migration** (event 21145), though both nodes have a switch
  of that name; a quick migration succeeds. An external switch is accepted, live and quick, while its network card has
  link on the target; with the target's card unplugged the cluster refuses the live migration the same way (21145), and
  a quick migration lands the virtual machine with no network (System 1255 follows). A card unplugged on the source
  does not stop a move. The receive now also records the target's external switches whose card is `Up`
  (`Get-NetAdapter`, matched by `NetAdapterInterfaceDescription(s)`), and the move refuses `protected_network` when a
  monitored adapter's switch is not one of them. `vm_nic_set` takes `clusterMonitored`, alone, on a clustered virtual
  machine. A teamed (SET) switch counts when one of its cards has link; teaming was not tried.
* **A move that fails** puts the message of the Hyper-V High Availability and FailoverClustering events that name the
  role into the failure, and is called failed after the short grace once such an event exists. Only the node's own log
  is readable as SYSTEM, so a quick migration that failed on the target says where to look.
* **Offline roles** (point 8). A virtual machine that was turned off keeps its configuration resource online, stays
  listed, and moves by quick migration as before. A role stopped as a whole is registered on no node, so nothing can be
  checked: receive, move and storage move refuse `role_stopped`. The verdict therefore still reads the nodes' lists.
* **Online before the move ends** (points 3, 4). `Test-Step` of the move waits for the migration job; the receive waits
  until WMI shows the virtual machine running or paused (`Get-VM` kept answering Saved in a long-lived process).
* **Cluster-Aware Updating as SYSTEM** (point 2). `Get-CauRun` warns that the other node refused its query; the warnings
  are dropped. A run that only another node coordinates may be invisible, so no move starts while any node's drain is in
  progress (`node_draining`), which is what a run does before it restarts a node, and both nodes of a move are still
  asked. No run was started to prove the detection of one.
* **Encryption** (point 11). Migration traffic is not encrypted by default. It is when the performance option is SMB and
  SMB server encryption is on. `cluster_status` reports both, and with the organization's setting off a live migration
  is allowed only when both nodes report both (each node checks itself again); a quick migration writes memory to
  cluster storage and stays refused.

## Amendments from the spike: W3-7b

What W3-7b (the unplanned failover, section 6.2) built differently from that section, because the spike's S9 and the
package's own lab runs on HV1 and HV2 found more, or because the section left a detail open and the safer choice was
taken. Where this list and section 6.2 differ, this list holds.

* **Gate 3 whitelists one state: a replica that is `replicating`.** S9 found that a replica whose primary is dead
  keeps showing Replicating (and Normal health) for as long as the spike watched, so the state cannot tell a dead
  primary from a live one: gate 3 only keeps the failover off a replica that is in any other state. Suspended and Error
  are not whitelisted (S9 never saw them on a dead primary's replica); a test failover that is open refuses
  `replica_test_open`, and a replica host whose own read is older than five minutes refuses `replica_state_unknown`.
  Because gate 3 protects so little, gates 1 and 2 and the typed `SPLIT-BRAIN <vmName>` are kept exactly as 6.2
  writes them.
* **Gate 1 is checked twice**, before the read of A is dispatched and again in the job's transaction, against the
  device's last agent contact (`primary_online` if A was heard within ten minutes). The console shows when A was last
  in touch and warns inside the ten minutes.
* **Gate 2, the inverted ADR-0117 read.** The server queues a host-wide `replica_status` read of A as the system and
  watches it for 20 seconds. Any sign that A took it (sent, started, a delivery, or any status other than queued,
  expired or canceled) refuses `primary_online` ("A answered the server's read just now; use a planned failover"). Only
  a read that is still queued after 20 seconds lets the failover go on. The read is left queued: if A comes back it
  answers it, and that answer is one more fresh read for the split-brain watcher. Each refused attempt leaves its read
  queued in the same way.
* **The replica host checks the primary itself.** The server injects `_primaryServer`, A's name from the device record
  (the F2 peer check already ties A to B's replication). Before anything starts, and again in the `fail_over` work
  step, B compares the first label of its replication's `PrimaryServerName` with it and refuses
  `replica_peer_mismatch` when they differ. Wave 2's late-replication check (`replica_primary_live`) runs in the work
  step as well.
* **A recovery point is checked before it is used.** The point must still be among the VM's checkpoints of the three
  Replica types; Hyper-V keeps only the newest, so one read a while ago may be gone: `recovery_point_missing`, nothing
  started. The `fail_over` step calls `Start-VMFailover -VMRecoverySnapshot` with it, or `-VM` for the latest.
* **The vTPM gate.** `RequireTPMOpenable` runs with A as the source and B as the destination. A's TPM read is normally
  old or missing (A is down), so the verdict was changed for a missing source: when B's own read of the replica says
  it needs no key protector, the VM has no vTPM and the gate passes; otherwise it refuses as unknown. A source read
  that exists is judged as before.
* **Roll back of a failover that succeeded is its own action, `replica_failover_rollback`** (tier 3, `hyperv.destroy`,
  the typed VM name): `Stop-VMFailover` from `failed_over_waiting_completion`. `op_rollback` rolls back only an entry
  that was interrupted, so it could not offer it. Hyper-V turns the running VM off and discards everything it wrote on
  B since the failover, and the dialog says so before the request is sent. **Complete** (`replica_failover_complete`)
  is a plain tier-3 action too, with the typed VM name, and the dialog says it cannot be undone.
* **`EndsVM` is false for the unplanned failover** (the VM keeps a copy on B whatever happens) and true for its Roll
  back (it turns off the running VM).
* **When A comes back.** S9 confirmed 6.2: the old primary starts by its automatic start action and, 30 to 60 seconds
  later, is Paused, mode Primary, Error, Critical. The watcher (`hyperv_replica_split_brain`, critical, policyless, on
  both hosts, no migration: the alert kinds are free text) compares the inventories of A and B for every unplanned
  failover record that went through. It asks for an inventory read of a host that is online and whose read is older
  than two minutes, raises the alert only when both reads are at most 15 minutes old, newer than the failover, and
  show the VM in a state that is not off, saved or hibernated on both hosts, and clears it on a later read showing
  either copy not live. It stops watching when A's whole inventory lacks the VM, when the VM was reversed from B, when
  a newer unplanned failover of the VM exists, or 30 days after the failover. Nothing is turned off automatically.
* **Protecting it again needs the old copy gone.** S9 found every reversal refused while A still holds the old copy,
  and a failed attempt already changes the replica's `ReplicaServer`. So after an unplanned failover a plain reverse
  (`switchOver=false`) is refused `old_copy_present` until A's fresh inventory lacks the VM (`replica_state_unknown`
  when A's inventory is older than five minutes). The removal is an explicit, audited step the operator chooses, in
  two actions on A: **Turn off the copy on A** (wave 1's `vm_turn_off`, tier 3) and then **Remove the old copy**, a new
  lifecycle action `vm_remove_old_copy` (tier 3, `hyperv.destroy`, the typed VM name). It refuses unless the copy is
  off or saved (`vm_running`) and its mode is primary or none (`replica_state`: a replica is never removed this way),
  and the server refuses it unless B's fresh read shows B holding the VM as primary or failed over
  (`not_failed_over`; `replica_state_unknown` when B's read is old). It removes the copy's replication (piped from
  `Get-VMReplication`), then the VM; its disks stay and are written into the inline journal as leftover candidates,
  so they appear in Leftovers. It is audited on both hosts (`hyperv.old_copy_remove_requested`). The console offers it
  only on A, from the split-brain banner and from the VM's Replication view when the copy is a primary in error that
  is off or saved.
* **The reversal starts the first copy.** S9 found that after the old copy is removed the reversal leaves B's VM
  Primary, ReadyForInitialReplication, and nothing replicates until `Start-VMInitialReplication`. `replica_reverse`
  gained a step `start_initial` between `reverse` and `start`: skipped when the replication already runs (the planned
  path, where the reversal replicates at once), otherwise it starts the first copy. It cannot be rolled back; its safe
  state says Resume starts the first copy. The lab put A's new replica in the folder A's authorization entry for B names
  (the folder chosen in "Allow this host to receive replicas"), so A must be set up to receive from B first.
* **A stranded record on A.** `checkPeerBusy(A)` is kept, so an open operation on A blocks the failover. An entry on a
  host that is gone is closed from Tasks with Close (offline), as for any host that is not coming back.
* **Step names.** `replica_failover_unplanned`: `fail_over` (work task; rollback `replica_undo_failover`), `start`
  (atomic, skipped unless `startVm`; failed when the VM does not run three minutes after it was started).
  `replica_reverse`: `fail_over`, `reverse`, `start_initial`, `start`. `vm_remove_old_copy` (inline journal):
  `plan`, `remove_replication`, `remove_vm`.

## Amendments after rc.57

* **Import with a copy and a new ID tidies.** Registering under a new ID writes a new configuration and leaves the
  copied configuration, guest state and runtime state of the exported ID beside it (a stray copy of the guest state for
  a vTPM machine). A last step, `tidy`, removes them. A file goes only when the export's manifest listed it, it is
  still what was copied (size and SHA-256), it is named by an ID that is neither the new machine's nor one of its
  checkpoints', no setting of the new machine names it, and no other machine uses the folder. It never fails the
  import. `vm_delete` with its files and Leftovers apply the same rule to what the import records and their tombstones
  remember (Leftovers numbers these items from 5000). An import whose record became a tombstone before this was built
  left no list, and its files are not recognized.
* **A missing folder can be made** (`createFolder`: `vm_export`, `checkpoint_export`, `vm_export_share`, `vm_import`
  with a copy, and File shares' `share_create`). Without it the refusal is `folder_missing` (`path_not_found` in File
  shares). Only missing levels are made; on a local disk never in Windows, Program Files or ProgramData, and never
  through a link or over a file. The Hyper-V operations make them in their first step, after writing each down as
  `madeFolder`; an operation that fails, is canceled or is rolled back removes them while they are empty, and so does
  the machine's later clean-up for a local folder. A folder on a share is made with the host's computer account.
  An export that fails keeps its staging folder for Leftovers (a made folder is not empty while it is there); deleting
  it there, its nested empty folders included, takes the made folders with it.
