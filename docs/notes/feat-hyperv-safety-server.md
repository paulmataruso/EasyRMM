# feat/hyperv-safety-server (W1-S-server): records, gate, watcher, holds, alerts

Branch from `int/hyperv` (e974d16e). The binding contract is `docs/notes/hyperv-safety-contract.md`; it is not edited.
Migration `server/migrations/98600_hyperv_operations.sql` (the integrator renumbers it).

## What was built

**Records and the gate (contract 1, 4, 5, 6.5).**
* `server/internal/winmod`: `Action.Operation`, `NoHold`, `Reserve`, `Registered`, `Control`; the catalogue check that an operation
  action declares a required GUID `opId`, changes the computer, and that no parameter name starts with `_`; the `_` rule in
  `Validate` (422 `reserved_parameter`). `winmod/operation.go` holds the gate's types (`OperationGate`, `OperationRequest`,
  `OperationCheck`), so that `jobs` and the new package share them without importing each other.
* `server/internal/jobs/winmod.go`: the gate is called in the creating transaction, per target, beside `PlacementGate`. It runs the
  preflight, its server-only parameters are merged before the job is signed, and `RecordOperation` runs in the job's `inserted`
  step, so a failed step-up leaves no record. An action of an operation, a control action or an action that deletes files never
  runs when no gate is set (`operations_unavailable`).
* `server/internal/hyperv` (new): `operations.go` (service, record reads), `gate.go` (`CheckOperation`, `RecordOperation`, control
  checks, `hold_release` in the request's own transaction), `preflight.go` (host_offline, agent_too_old, EasyPatch capability,
  restart_pending, vm_operation_open, clustered_vm, clustered_host, reservations, `_registeredVmIds` and `peer_inventory_stale`),
  `apply.go` (settlement from `op_status`, adoption, tombstones, start results, control results), `holds.go`, `alerts.go`,
  `opwatch.go` (the watcher, the six-hour rule, the after-rollback read, housekeeping closes), `close.go` (closing a record whose
  host is away). `server/internal/hyperv/blockers` is `BlockersOf` (see the departures).
* `server/internal/httpapi/hypervapi/operations.go`: list and get records, `close-offline`, `run-now`. Resume, Roll back, Close,
  Release hold and Cancel are winmod actions and use the existing `POST /devices/{id}/winmod/{action}`.
* `server/internal/tenancy`: the organization setting `hypervRebootHoldHours` (1 to 48, default 8).

**The hold (plan 1b.4).**
* `jobs.hv_held` is set at job creation for restart, shutdown, a stop or restart of vmms, vmcompute, ClusSvc, BITS or Winmgmt, a
  software run, and a script whose text matches `scriptlib.RestartsComputer` or `scriptlib.StopsHyperVServices` (the widened,
  exported pattern, `scriptlib/rules.go`).
* `delivery.go`: `claim` leaves a held kind queued while a hold is live, stamps `job_runs.held_at` the first time it does, and never
  lets a run that was stamped go by itself once the hold ends (a one-off waits for **Run now**); a run of a scheduled task's window
  has `held_window`, goes when the hold ends inside the window and otherwise expires at the window's end (`held_past_window`).
  `claim` never puts a held kind and an operation run in one answer. The queued clause of `oneMaintenanceAtATime` skips held runs.
* `Run.Held` has two new values, `hyperv` and `hyperv_confirm`; `RunNow` and `POST /hyperv/held-runs/{id}/run-now` confirm one.
* `jobs.Sweep` words the expiry of a held run and raises the alert `hyperv_held_run` (audit row `device.held_run_expired`); a run
  the host refused with exit code 3 ends `failed` ("Held by a Hyper-V operation; not run.") with the same alert.
* `schedule/runner.go`, `jobs/maintenance.go` (and the script and software inputs) carry `HeldWindowEnd`.
* EasyPatch: `askRestart` waits (and retries) while a hold is live; the console restart answers 409 `hyperv_hold`;
  `AgentHoldsForHyperV = "hyperv-hold"`; `easypatch.Service.HoldCapability` and `RestartActive` feed the preflight.
* Retire and organization moves: `blockers.CheckBlockers` from `devices/move.go` (organization move) and `agents/removal.go`
  (request and force). A move to another site of the organization takes the records' `site_id` with it.
* Updater rollback: the watcher compares the newest `updater.rolled_back` audit row with `hyperv_reconcile.reconciled_at` and reads
  every Hyper-V host at once.

**Web.** Tasks is one list: Operations (a row per record, the safe-state sentence, the steps, Cancel / Resume / Roll back / Close /
Release the hold / Leftovers, in the one row menu and on right-click) and Other Hyper-V jobs (jobs no record names). The device
header shows a hold badge; the run page shows "held: confirm to run" with **Run now**. Typed names, the epoch and the step-up are as
the plan's tiers say. UI lint passes.

## Departures from the contract

1. **`BlockersOf` lives in `server/internal/hyperv/blockers`**, not in package `hyperv`. `devices` and `agents` import it, and
   `hyperv` imports `winmod`, which imports `modules`, which imports `devices`: a single package would be an import cycle.
2. **`_registeredVmIds` is limited by the 16 KiB params bound** (`agentproto.MaxParamsBytes`), not 20,000 IDs: about 400 VMs. A longer
   list refuses with 409 `vm_list_too_large` before any job (nothing is deleted). Raising the bound needs a new agent capability.
3. **`op_status`'s `opIds` is sent as one comma-separated text**, because the winmod framework has no list parameter. When the host's
   action does not take it, the watcher reads in full instead. The same gap affects `leftovers_delete`'s `items` array: the host
   package needs a list or JSON parameter type (the console sends the contract's array).
4. **`operation_exists` (409) carries `opId` and `state` in its fields**, not the whole record; the console reads the record by ID.
5. **Typed confirm and step-up use the framework's `<action name>:<subject>`** (`hyperv.op_close:<VM name>`), not `close:<VM name>`.
   `op_close`, `op_resume`, `op_rollback` need a `vmName` parameter and `hold_release` a `computerName` parameter for the subject;
   the contract lists neither. Where a record has no VM, the console sends the operation's kind.
6. **`hold_release`'s server hold is cleared in the request's transaction as the contract says, and `job_cancel` escalates to
   step-up through `OperationCheck.StepUp`** (tier 3 unless a record of this computer names the job).
7. **`peer_inventory_stale` is checked for every `op_rollback`** (the server cannot tell whether a rollback deletes) and for every
   action with `Registered` that is not a plain read; `leftovers_list` is sent anyway.
8. **Reservations are keyed by volume ID the action reports.** The server cannot map a path to a volume ID, so an action's
   `Reserve` returns the volume IDs (the console sends the volume from the browse dialog). Stored as `{device: {volume: bytes}}`.
9. **A VM-less operation conflicts with open operations of its kind only through its VM**; host-wide kinds are those whose name
   starts with `host` (any open record conflicts with them, and they conflict with any).
10. **Housekeeping close**: only the server (system caller) may send `housekeeping:true`, only for a record that is closed here with
    `close_pending`; it skips the typed confirm and the step-up, which the person gave when they closed the record.
11. **Severity of `hyperv_operation_interrupted`**: a change drops the module's snapshots (framework rule), so the inventory that
    says where a VM runs is often missing when an interruption is first seen. The alert opens as a warning and the watcher makes it
    critical (and asks for the inventory) as soon as an inventory says the VM runs nowhere.

## Decided in review

* `restart_pending` reads runs of held kinds (not software) that are sent, running, or succeeded in the last ten minutes, and the
  device's `device_expected_offline` row; the EasyPatch restart job comes from the patching service.
* An operation that progresses again after its hold lapsed on a stall gets the hold back, unless a person released it.
* `not_started` codes are the contract's list plus `restart_pending` and `clustered_host`; `import_disk_outside` is not on it (it can
  come from a runner step, so only the journal can say).
* A record the journal later shows as open after the server settled it `not_started` follows the journal.

## Proven where

* Linux integration tests against a real PostgreSQL (`go test -tags integration`), in
  `server/internal/jobs/winmod_hyperv_safety_integration_test.go` and `winmod_hyperv_hold_integration_test.go`, plus
  `devices/move_integration_test.go` and `agents/removal_integration_test.go`. They cover: the record in the job's transaction; the
  same `opId` giving 409 and no second job; forged `_` parameters giving 422 and injected ones inside the signed parameters; a failed
  step-up leaving no record; every preflight code including each `restart_pending` source and the EasyPatch tiers; reservations
  summed per volume; `not_started` / `unknown` rules including a redelivery; settlement from the journal and tombstones; adoption and
  the rollback read; the hold in every open state, the held restart that never runs late, Run now, the window's expiry, host refusal,
  and the hold's lifetime (progress, stall with the warning, ceiling, interrupted); control actions with epoch, step-up and typed
  names; closing a record whose host is away and its housekeeping close; the VM list and its staleness; the alert severity;
  blockers for retire and organization moves.
* Unit tests: version comparison, state mapping, progress hash, the widened restart and service patterns, the `_` rule and the
  catalogue checks.
* Web: `tasks/tasks.test.tsx` and the existing suites.

## Not done, and why

* **No real host.** The host side (journal, runner, `op_status` and the nine `ops/` actions) is W1-S-host's. The server side was
  tested against stand-in actions with the contract's shapes. The first proof is the walking skeleton.
* **EasyPatch `askRestart`** has no test: its restart rows need the engine stand-in. The console 409 and the hold read have a unit test
  (`easypatch/hyperv_test.go`). The integrator may want one test with the engine stand-in.
* `hvlib` was not touched (the freeze rule), and the maintenance and library scripts' host-side hold checks are W1-S-host's.
* Wave-3 relationships (peers) are in the schema (`peer_device_ids`) and the queries, but nothing sets them yet.
