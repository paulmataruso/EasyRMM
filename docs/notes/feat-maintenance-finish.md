# feat/maintenance-finish: scheduled maintenance, slices 4 and 5

Branch `feat/maintenance-finish` from origin/main a1281a41 (rc.39). Migration `99980_maintenance_finish.sql` (the
integrator renumbers it). No new ADR: feature 11 has no ADR of its own, so the design is amended in the
[feature plan](../architecture/feature-plan-msp.md#11-scheduled-maintenance-tasks) (*Amended 2026-12-12*), and the
operator guide is [scheduled-maintenance.md](../operations/scheduled-maintenance.md).

## Built

* **Report and outcome** (`schedule/report.go`, `assess`): when every job of a finished run has ended, the run gets
  `outcome`, `report` and `failed_devices`. Runs after `Fire`, every 30 seconds, one query that skips runs with open jobs.
* **Failure notices**: one notice per task (`scheduled_task_failed`, through `notify.RaiseNotice`, so the console and the
  channels' `notices.opened` event carry it), and an alert `task_failed` per failed computer (unique open alert per
  computer and task, closed when the task next finishes there). A run that never started (owner disabled, script changed)
  is a failed run with a notice and no per-computer report.
* **Retry only what failed**: `POST /scheduled-tasks/{id}/runs/{run}/retry`, a new run with `only_devices`, through the
  ordinary `execute`/`launch` path, so the owner, script hash, window, stagger and approval are checked again. Once per run.
* **Approval**: sensitive steps (restart, shutdown, service stop/restart, software uninstall) wait for a second person.
  Bound to a fingerprint of step and targets. `POST .../approve`, `GET .../preview` (the dry run). Migration marks existing
  sensitive tasks `legacy` so an upgrade does not stop them.
* **Calendar**: `GET /scheduled-tasks/calendar` (runs made, runs to come, outside-window and waiting marks) plus the
  maintenance windows that allow tasks (`notify.WindowCalendar`). Console: the **Calendar** tab, the report dialog, the
  approval and dry-run dialog.

## Departures

* F5's general approvals do not exist, so approval is built here for this feature only (small, on the task row). The plan's
  "servers confirmed by name" is the dry run's list on the approval dialog, not typed confirmation.
* A super administrator may approve a task they saved last (audited `selfApproved`); otherwise a one-administrator
  organization could never run a sensitive task.
* A retry honours the maintenance window like any run; one outside it is skipped, with the reason in its history.
* No Playwright spec: the calendar is a tab on an existing page and is covered by vitest with the fake API.

## What the real-machine proof must show

1. A scheduled script on two computers, one made to fail: after the last job ends the run says *partial*, the report lists
   both, the notice and one alert appear, and a notification channel gets the notice.
2. **Retry** reaches only the failed computer (check the new job's computers), and a clean retry closes the alert and the
   notice.
3. A restart task saved by one administrator does not run until another approves it; the dry run lists the computers by name;
   changing its targets takes the approval away.
4. A task held to a window shows on the calendar inside the window, and a moved window turns its coming runs yellow.
5. A task that existed before the upgrade (restart, shutdown) still runs after it.

## Gates run locally

* `go test -tags integration` of `schedule` (82.0 percent, floor 80) and `notify` (floor 78); unit test of the window
  occurrences; `go vet`; `GOOS=windows go vet ./agent/...`; web `tsc` and vitest of the scheduled pages.
* Existing tests for restart, shutdown and service-restart tasks now approve the task first (`f.approve`).
