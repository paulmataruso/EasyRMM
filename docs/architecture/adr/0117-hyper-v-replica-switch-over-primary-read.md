# ADR-0117: A server-side primary read gates the Hyper-V Replica switch-over

* Status: Proposed (2026-12-18). Lands with wave 2 (WP-R) in PR #198.
* Asked for by the owner: a two-phase switch-over (confirm the primary, then fail over) and a break-glass
  cancel for a stranded primary. The mechanism here is decided in review and can be overturned by the owner.
* Builds on: ADR-0099 (Hyper-V management; operations run agent-side, the server reads and settles),
  ADR-0055 (step-up), ADR-0076 (risk tiers), ADR-0073 (winmod framework).
* Amends: ADR-0099. ADR-0099's model keeps the server out of the runner loop — an operation's steps run
  agent-side as one winmod job, and the server only ever dispatches a READ or the housekeeping close
  (`opwatch.go`: "It never sends anything that starts, cancels or changes Hyper-V work: a read, and the
  housekeeping close."), never a step that starts or changes Hyper-V work. This ADR carves a bounded
  exception for ONE operation.

### Context

A planned Hyper-V Replica switch-over (`replica_reverse` with `switchOver`) raises the virtual machine on the
replica host. It is only safe if the PRIMARY is, at that instant, prepared for failover and off. If the
primary's preparation was cancelled outside EasyRMM moments earlier, switching over raises a stale copy while
the primary still runs — split brain, data loss.

Today the switch-over verdict (`switchOrder`, `server/internal/hyperv/replica_gate.go`) reads the primary's
replication from the STORED `hyperv.replica_status` snapshot (`readReplicaHost`) and trusts it while it is
fresh within `SwitchSeenMaxAge = 60s` (measured on `clock_timestamp()`). That snapshot is only ever produced
by a UI/tab-triggered read (there is no periodic refresh of `replica_status` — the action has no schedule). So
the trust rests on a client-triggered read up to ~60s old: a residual window in which the primary could have
been cancelled out of band. The UI also runs `checkPrimaryPrepared` as an advisory pre-check, which narrows
but cannot close the window and must not be in the trust path.

There is no synchronous module read in EasyRMM: a read is an asynchronous job (`RunWinmod` enqueues, the agent
reports back later, the server ingests the result and its snapshot, and callers read `ReadWinmodResult` or the
snapshot). And no server-side hook runs between an operation's agent-side steps. So the fix cannot be a
synchronous read inside the preflight, nor an in-operation re-check.

### Decision

For the replica switch-over ONLY, the server performs a fresh, server-INITIATED read of the primary (the
source host) as a safety gate, on the operator's critical path, immediately before it creates the failover
job — and refuses the switch-over if that read cannot be taken.

Concretely (a "bounded-blocking coordinator", `server/internal/jobs/hyperv_switchover.go`):

1. When a `replica_reverse` with `switchOver=true` is submitted, before anything is dispatched the server first
   authorizes the caller to act on the primary (`AuthorizeSwitchOverPeer`, in a read-only transaction in the
   caller's scope): the primary is in the device's organization and the caller holds the action's permission at
   the primary's site — the same peer-identity authorization the two-host preflight does. This runs before the
   read so the server never dispatches a read of a host on behalf of a request it would refuse as unauthorized
   (and an unauthorized request still leaves no job). Then the server dispatches a HOST-WIDE
   `hyperv.replica_status` read of the primary (`peerDeviceId`) via `RunWinmod` with a system caller. A
   host-wide read lands in the same `params_hash=''` snapshot the gate reads.
2. It bounded-polls `ReadWinmodResult` for up to ~20 seconds.
3. If the read does not settle successfully within the budget — the primary is offline, the job expires, is
   lost, times out, or reports a failure — the switch-over is REFUSED (`replica_primary_unconfirmed`). The
   server does NOT fall through to the stored snapshot and does NOT fail over on an unconfirmed primary.
4. On a successful read the server continues to the normal failover job creation. Its existing preflight
   (`switchOrder`, reused unchanged) now judges the fresh, server-ingested snapshot via `readReplicaHost`,
   with the same freshness/recency rules (`SwitchSeenMaxAge`, newer than the preparation, newer than any later
   operation of either host). Because the server's read was just taken, those rules are satisfied with a
   near-zero-age read rather than a ~60s client-dependent one.

The replica host also looks, right before `Start-VMFailover`, for a replication that arrived after the failover
step began, and refuses if it sees one (`replica_primary_live`). That check is **not** the guard against a split
brain: it only sees a primary whose replication cycle happens to fire in those seconds, and only when the time can
be read. The server's fresh read of the primary is the guard.

This is a bounded exception to ADR-0099: the server already may dispatch a READ (opwatch allows it); what is
new is that one read is on the operator's critical path and a single subsequent state-changing dispatch
(`Start-VMFailover` on the secondary) is gated go/no-go on its result. The exception is confined to this one
operation; everything else keeps ADR-0099's model.

The read does NOT write a `hyperv_operations` row (it is a plain `PermHyperVView` read; `needsGate` is false),
so it cannot bump the "newest operation" recency check against which the switch-over's own fresh read is
compared.

#### Break-glass cancel (F6)

Cancelling a prepared primary (`replica_failover_planned` mode `cancel`) is a LOCAL `Stop-VMFailover` on the
primary and needs nothing of the partner. But the gate refuses it when it cannot rule out that the partner has
already switched over (no record and no fresh read of the partner — `replica_state_unknown`). With the partner
host DOWN this strands a prepared primary.

A break-glass forced cancel recovers it: with a typed acknowledgement `SPLIT-BRAIN <vmName>` in the request's
acks (distinct from the base `hyperv.replica_failover_planned:<vmName>` confirmation, so one paste cannot
satisfy both), AND the action's existing step-up, the gate overrides ONLY the can't-confirm (unknown)
refusals. The force is keyed solely on the presence of that ack (`hasAck`); there is no separate `forceCancel`
flag, and the UI's "force" checkbox simply gates whether the ack is sent. It STILL refuses on any positive evidence the partner switched over
(a fresh read showing the partner is primary/failed-over, or a settled reverse record), and STILL enforces the
F2 peer-identity check (never force a cancel against a host that is not this VM's replica host). The forced
cancel records `forced`, `forceAck` and `primaryUnconfirmed` in the operation's audit.

### Undoing "Allow this host to receive replicas"

`hyperv.replica_unconfigure_host` (operation `replica_unconfigure`) undoes `replica_configure_host`, with the same
permission, typed confirmation, step-up and device-change gate. It does not ask for the organization's opt-in.

- The server counts as set up by EasyRMM only while it has an authorization entry with the trust group `EasyRMM`. The
  journal does not decide this: a record may be of a set-up that was turned off by hand since.
- On such a server it removes those entries. The server, its authentication and the firewall
  rule go back to what the set-up's journal entry recorded; with no record, the server and the rule are turned off.
- Entries with another trust group, "allow from any server" and certificate replication are not EasyRMM's: they keep
  the server on.
- A server that is on with no `EasyRMM` entry was not set up by EasyRMM, whatever old records say. It is refused
  (`replica_not_ours`) until the operator also ticks the dialog's confirmation (`notOurs`). Then only
  `Set-VMReplicationServer -ReplicationEnabled $false` runs: authorization entries, authentication, storage and firewall
  rules are not touched, and Roll back turns the server on as it was found.
- A host that holds a replica, or a primary prepared for a planned failover (the reversal comes back to it), is refused
  (`replica_vms_receiving`), naming the virtual machines.

### Not in scope / known gap

EasyRMM has no unplanned/disaster failover (raising the replica when the primary is actually DOWN):
`switchOrder` requires a prepared primary, and a dead primary cannot be prepared. That is a separate,
risk-acknowledged feature needing its own ADR and the same typed-confirmation treatment as the break-glass
cancel; it is deliberately not addressed here.

*Later:* ADR-0115 section 6.2 adds the unplanned failover, and with it widens this ADR's exception with the opposite
meaning: the server dispatches the same host-wide read of the primary and waits 20 seconds, and the failover is
refused if the primary takes the read. Only a read that is still queued lets it go on. See ADR-0115, "Amendments from
the spike: W3-7b".

### Alternatives considered

* A fully asynchronous continuation (record the switch-over as "awaiting primary confirmation", dispatch the
  read, and advance to the failover or settle as refused from the read's result ingestion, so nothing blocks
  the request). Cleaner and avoids holding a request open, but needs a new server continuation hook on read
  settlement. Deferred as a possible future refinement; the bounded-blocking coordinator is simpler and the
  least new surface on a safety-critical path.
* Hand-building the `seenVM` from `ReadWinmodResult.Data` instead of re-reading via `readReplicaHost`. Rejected
  to avoid a second parser and a clock-basis mismatch: because the result and its snapshot are written in one
  transaction, once the read settles the snapshot already exists and `readReplicaHost` computes the exact
  `now()`/`clock_timestamp()` ages the verdict compares against.
