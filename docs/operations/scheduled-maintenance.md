# Scheduled maintenance: failures, retries, approval, calendar and reports

This guide covers what happens around a scheduled task's runs (feature 11, slices 4 and 5; the
[feature plan](../architecture/feature-plan-msp.md#11-scheduled-maintenance-tasks) has the design). Making a task, its
schedule, its windows and its stagger are in [Scripts and jobs](scripts-and-jobs.md).

All of it is on **Scheduled tasks** in the console: the **Tasks** tab and the **Calendar** tab.

## What a run came to

A run's state says whether EasyRMM made the jobs. The jobs then take time: a computer may be offline for hours, and a
job waits up to the task's *wait* setting. When the **last job of a run has ended**, EasyRMM writes the run's **report**
and gives the run an **outcome**:

| Outcome | Meaning |
|---|---|
| succeeded | Every computer finished |
| partial | Some computers failed (the job failed, timed out, was lost or expired) |
| failed | No computer finished, or the run did not start (its history says why) |

A job someone cancelled is shown in the report and is not a failure.

Open **History** on a task, then **Report** on a run (or click a past run on the calendar). The report counts the
results and lists each computer with its result, the error and a link to its job. It lists up to 500 computers,
failures first; the counts and the retry cover all of them.

## Failure notices

A run that comes out **partial** or **failed** raises:

* **A notice**, "Scheduled task X failed on 2 of 12 computers", for the organization, shown with the console's other
  notices and sent by its notification channels like them. There is one open notice per task. It closes by itself when a
  later run (or a retry) comes out clean.
* **An alert on each failed computer**, "A scheduled task failed" (kind `task_failed`), with the error. The organization's
  alert rules and maintenance windows treat it like any alert. The alert closes by itself when the task next finishes on
  that computer.

The notice and the alerts are the only things a run raises; a skipped run (a window that is closed, a missed run) raises
none.

## Retry only what failed

On a run's report, **Retry the N computers that failed** makes a new run that reaches those computers and no others. It
is the same task: the same step, the owner's permissions and the script's hash are checked again, the window and
the stagger apply, and a sensitive task must still be approved. It is audited as `automation.retry`.

* A run is retried once. The retry can itself be retried.
* A retry that finds the window closed is skipped, and its history says so.
* It needs the permission to change the task, and the step-up the task's own saves need.

## Approval of sensitive tasks

A task that **restarts or shuts down** computers, **stops or restarts a service**, or **uninstalls software** waits for a
second person before it first runs. The notice "Scheduled task X is waiting for approval" says so; the task shows
**Waiting for approval**, and each run until then is skipped with that reason.

* A person who may change the task at that scope clicks **Approve** on the task. The dialog shows the **dry run**: the
  computers by name, with their platform and whether they are online. Nothing runs.
* **The person who last saved the task cannot approve it.** A super administrator may as a last resort; the audit record
  (`automation.approve`) says `selfApproved`.
* An approval stands for **what the task does and whom it reaches** (its step and its targets). Changing either takes the
  approval away; changing the name, the time, the window or the stagger does not.
* Tasks that existed before this release keep running. They need approval the next time their step or targets change.
* A script task and a service *start* need none.

The **Dry run** button on any task shows what it would reach if it fired now, and whether it would start (the window is
closed, or it is waiting for approval).

## Calendar

**Calendar** shows a month, with each task's runs by day: the runs that were made (green when they finished, yellow when
some failed, red when they failed) and the runs still to come (blue). Choose an organization or a site to narrow it.

* **Maintenance windows** that allow tasks appear as grey lines on the days they open, in their site's zone.
* A coming run that **would be skipped** is yellow, and its tooltip says why: it falls outside the maintenance window its
  task is held to (a window that was moved or switched off after the task was saved), or the task is waiting for approval.
* Clicking a past run opens its report.
* Times are in the browser's zone. A task still runs in the zone of its site or organization.

A month is at most 62 days; the calendar lists at most 200 coming runs per task.

## Permissions and audit

| Action | Needs | Audit action |
|---|---|---|
| Read the report, the calendar, the dry run | The task's permission, or `job.view`, at its scope | none (reads) |
| Retry | Change the task (`script.run`, `software.manage` or `disk.selftest` at the scope) and step-up | `automation.retry` |
| Approve | The same, and not the person who last saved the task | `automation.approve` |
| The report itself | The server | `automation.run_assessed` (outcome and counts) |

## What to check on a real fleet

* A task fails on one of two computers: the notice, the one alert, and the retry reaching only that computer.
* A restart task made by one administrator waits, is approved by another, and then restarts.
* A task held to a window shows on the calendar only inside that window.
