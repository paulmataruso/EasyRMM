# int/hyperv phase 0c integration (host safety, server safety, skeleton fixes)

Merged into `int/hyperv`: `origin/main` (rc.22), `feat/hyperv-safety-host`, `feat/hyperv-safety-server`,
`feat/hyperv-core-fixtures`. The contract `hyperv-safety-contract.md` has an "Integration amendments" section with the
decisions below. Migration `98600_hyperv_operations.sql` keeps the builder prefix; the release integrator renumbers it.

## Reconciled (decided in review)

* **`opIds`, `leftovers_delete` `items`:** one comma-separated text on both sides (no list parameter type). GUIDs and
  `<GUID>:<index>` pairs cannot hold a comma, quote or space; the host pattern allows 50 of them. The console sends the text
  and stops at 50 picks.
* **Typed confirms:** `hyperv.op_resume|op_rollback|op_close:<vmName>`; `hold_release` and `leftovers_delete` take `device`
  (the computer's name) and confirm with it.
* **`_registeredVmIds`:** one text of 8-character VM ID prefixes, sorted, no separator. About 1,600 VMs fit in the agents'
  16 KiB bound. A prefix match on the host only ever keeps a file; whole-ID matches against the VMs the host knows still
  keep as before. The server refuses `vm_list_too_large` when it does not fit; nothing is skipped. The host reads the text
  or an array of prefixes or full IDs, and refuses anything not hex. `hvlib` `ConvertTo-RegisteredSet`; cases in
  `scripts/ci/hyperv-standins/cases/ops.ps1`; Go tests in `server/internal/hyperv/registered_test.go`.
* **`operation_exists`:** `opId` and `state`; the console message needs nothing more.

## Skeleton fixes

* `vm_restart` `no_integration` says "restart" (the console table says "shut down or restart").
* A step's percentage never goes back while it runs (`Set-OpStep`); Tasks shows the highest value seen per running job.
* `status.counts` is null while the service is not running; the Overview shows "Unknown" and the service state.
* Docs: a finished Hyper-V task stays on the host about five minutes (`TimeBeforeRemoval`).

## Not proven here (real host: S15 to S19)

Replica job types in the cancel tables, BITS steps, the two-host SMB open-file case, AllSigned, a killed runner and the
task's restart events, `TimeBeforeRemoval` as seen by S18, and a 1,000-VM list on a real host.
