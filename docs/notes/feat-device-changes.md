# feat/device-changes (package CH): one open change per computer

Base: `origin/main` (rc.21). Migration prefix `99200`. Plan: section 2.5 and section 6 item 5, with the answer to B2 in
section 11.

## What was built

* **Table `device_changes`** (`server/migrations/99200_device_changes.sql`). Columns as plan section 2.5, plus
  `next_check_at`, `keep_due`, `already_reverted`. A partial unique index on `device_id` where the status is `armed` or
  `reverting` is the hard rule: the database refuses a second open change on a computer. RLS: read, insert and update
  through the computer's own policy; settling uses the system scope.
* **`server/internal/changes`** (package CH):
  * `Gate(tx, device, kind, action)` refuses `revert_pending` for a registered write (or for opening a change) while the
    computer has an open change, or a registered `Blocker` names an open operation.
  * `Open` (called by jobs, in the transaction that creates the job): inserts the row as `armed`, or turns a preview into
    `armed`. `NeedPreview` demands a preview of the same `specSha` made in the last 15 minutes (`preview_required`).
    An operation ID is used once (`op_used`).
  * `Preview` records a preview (`previewed` row).
  * `Settle(tx, opID, HostRecord)`: a module's native recorder passes the host's record into the row. A closed change
    never reopens. A keep that arrives after the host reverted settles as `reverted` with `already_reverted`.
  * `Keep` and `Revert`: permission is the module's, on the computer; a closed change is answered with its outcome and
    no job is sent. `MarkUndone` for ADR-0051-style undo after keep.
  * `Run` / `Process`: sends the keep job of a `roundtrip` change once the host reports it armed (kept by the server,
    never by a person), and reads the host's record at deadline + 2 minutes, then hourly (`Status` job).
* **`jobs` hunks** (`native.go`, `hardening.go`, `service.go` one field): `NativeJob.Action` and `NativeJob.Change`
  (`ChangeRef`), the `ChangeHook` interface and `SetChangeHook`. `CreateNativeJob` gates and opens the change inside the
  creating transaction. `CreateHardeningJob` gates apply and undo (not check) for both platforms. The gate has no effect
  until `changes.New` sets itself as the hook.
* **`httpapi/changesapi`**: `GET /devices/{id}/changes`, `POST .../{opId}/keep` (tier 1), `POST .../{opId}/revert`
  (step-up). One `app.go` change set (import, field, constructor, route, `Run`).
* **Web**: `web/src/api/changes.ts` (`useDeviceChange`, polls every 3 s while a change is open) and
  `web/src/components/RevertBanner.tsx`: countdown, "Test your sign-in from where you usually connect", Keep the change,
  Revert now, "Keep not delivered yet", and the outcome (kept, put back, already put back, failed, refused, unknown).
  A change the server keeps shows no Keep button.
* `scripts/ci/check-coverage.sh`: `changes` floor 85 (measured 86.2).

## How a module uses it (for FW2, FW3, S1, S2, WP-M1)

1. At start-up: `changes.RegisterWrites(kind, "rule_add", ...)` for every write of the kind, and
   `changes.RegisterModule(Module{Name, Perm, Keep, Revert, Status})`. The three builders return a `jobs.NativeJob`
   (never gated).
2. A write that opens a change sets `NativeJob.Change = &jobs.ChangeRef{OpID, Module, RoundTrip, WindowSeconds, Spec,
   SpecSha, NeedPreview}`. A write that does not open one sets `NativeJob.Action`. Reads leave both empty.
3. The module's native recorder reads the host's record from the job output and calls `changes.Settle`. Host states:
   `armed`, `kept`, `reverting`, `reverted`, `already_reverted`, `revert_failed`, `refused`, `unknown`. This applies to
   the apply, keep, revert and status jobs alike. A previewing action calls `changes.Preview`.
4. The host side (Linux `linuxrevert`, Windows `hostrun`) must return its record's state in the result line. That is
   LR and HR's work; this package fixes only the word list above.

## Join with Hyper-V (`feat/hyperv-safety-server`, contract `docs/notes/hyperv-safety-contract.md` on `int/hyperv`)

Read at `origin/int/hyperv`; `feat/hyperv-safety-server` itself was not pushed when this was written. Nothing is
duplicated: Hyper-V's operation records (`recorded` ... `unknown`, with holds and the `OperationGate`) stay Hyper-V's.
This package is a revert window for a change on one computer, not an operation journal. They join in two small places:

* **Hyper-V's external-switch actions are changes** (module `hyperv_switch`, WP-X's revert). They use `ChangeRef` the same
  way, so the unique index covers them with the firewall, SSH and hardening. WP-M1 then adds a per-module gate list in
  `jobs/winmod.go` that calls `changes.Gate(tx, device, kind, action)` for `hyperv_switch` writes (generalising
  `OperationGate`, as plan 2.5 says). That edit is WP-M1's, after X3; this package does not touch `winmod.go` or
  `delivery.go`.
* **Open Hyper-V operations block firewall, SSH and hardening writes** (and the reverse is the unique index). Hyper-V's
  server package calls `changes.AddBlocker(func(ctx, tx, device) (reason string, err error))`, which looks up its open
  records for the device (`recorded`, `sent`, `running`, `interrupted`, `adopted`, `unknown`) and returns the reason text.
  Which actions that should block is Hyper-V's to say; the hook is there and tested.
* The keep, revert and status jobs must never be held by Hyper-V's host holds. WP-M1 adds them to the exempt list in the
  claim rule of `delivery.go` (plan 2.5, "Holds").

## Proven

* PostgreSQL integration tests (`server/internal/changes/changes_integration_test.go`, tag `integration`): one open row
  per computer; gate across modules (second change, plain write, hardening apply refused, reads, other computer and the
  change's own jobs pass); the database refuses a second armed row; blocker; preview required (missing, other hash,
  older than 15 minutes, used ID); keep after the host reverted settles `already_reverted` and sends no job; closed
  changes never reopen; unknown change fails the result; round-trip auto-keep only for `roundtrip`; settle watcher reads
  once and then hourly; the `Run` loop; tenant isolation (list, get, keep, revert and the RLS scope).
* Web: `revertBanner.test.tsx`, 13 tests (countdown, keep, revert, round trip, time up, reverting, six outcomes,
  nothing when old).
* Not run on a real computer: nothing in this package touches a host. Real proofs belong to LR, HR and the modules.

## Decided in review

* Gate by `(job kind, action)` registered by each module, and by the presence of a `ChangeRef`; no module is gated until
  it registers. Hardening apply and undo are registered here, as the plan lists them.
* Row status `unknown` closes the change (the host has no record), so it does not hold the computer shut forever.
  `revert_failed` also closes it; the banner tells the person to check the computer.
* The server's own keep (round trip) leaves `kept_by` empty and is audited as `automatic`.
* Default window 600 s (180 s for a round trip); 60 to 1800 s allowed (plan: 5 to 30 minutes for people; the lower limit
  is the 3-minute window with room).

## Not done, and why

* No module registers itself here (FW2, S1/S2, LR, HR, WP-M1 own their kinds and recorders).
* `jobs/winmod.go` and `delivery.go` hunks (WP-M1, after X3).
* No API handler tests: the plan's floor of 80 for the API package is not met (as for the other firewall API packages,
  which have none). The service behind it is covered.
* No Playwright test (no page mounts the banner yet; FW4a and S3a place it).
