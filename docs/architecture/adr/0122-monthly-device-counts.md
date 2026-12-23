# ADR-0122: Monthly device counts

* Status: Accepted (2026-12-23).
* Refines: [ADR-0029](0029-reports.md) (reports), [ADR-0050](0050-removing-a-device.md)
  (removing a device).

## Context
An MSP bills its customers by the number of devices they had in a month, and
nothing reports that. The device list only knows today: removing a device
deletes its row and, by cascade, what hangs from it, and no row says in
which months a device checked in.

The audit log records enrollments, approvals and removals, but not
check-ins, a device's kind (workstation or server) over time, or the
discovered devices that were merged away, so a past month cannot be rebuilt
from it exactly.

## Decision
* **Record facts while the month runs.** `device_months` holds one row for
  each device and organization in each calendar month: its site, platform,
  what decides its kind, and whether it checked in. It has no foreign keys,
  so removing a device, site or organization leaves it. Triggers on
  `devices` write it when a device is enrolled, removed, moved, changed, or
  checks in for the first time in a month; every other heartbeat is filtered
  out by the trigger's condition. A recorder writes every enrolled device
  into the current month at start and every hour, so that a computer that is
  off all month is still counted. A past month is never written again.
* **Months are calendar months in UTC**, whatever time zone the organization
  or site is in, so that one boundary holds for all.
* **Devices enrolled** is every device that was enrolled at any time in the
  month, including ones removed during it. Approved devices are enrolled
  devices; requests waiting for approval are not devices yet. **Checked in**
  is those whose EasyRMM agent checked in during the month. Workstations,
  servers and the operating system families split the enrolled devices, with
  the kind the device list shows.
* **Not counted:** devices only MeshCentral knows (no EasyRMM agent),
  records that only hold a management controller, Quick Assist computers, and
  a record that a newer enrollment of the same computer replaced (from the
  month the server notices; earlier months keep it).
* **A Hyper-V guest with the agent is an ordinary device** and counted once,
  as is its host. A guest known only through its host is not a device.
* **A device moved to another organization counts only in the one it ends
  the month in.** The move takes the month's row from the old organization,
  and the months before stay where they were, so one computer is never billed
  twice in a month. (First built as counting for both; changed before release,
  2026-12-23.) The hourly recorder drops an old organization's row that a move
  raced with. A move between sites of one organization is one device, under
  the site it was last in.
* **No estimates.** `device_count_months` says which months were recorded and
  since when. A month without it reads *Not recorded*, with empty counts, not
  zeros. The month recording began reads *Recorded from* that day.
* **Kept for 36 months** besides the current one; older months read *No
  longer kept*.
* **The report** is *Monthly device counts* (`device-counts`), one row for
  each organization or each site, with `month` (the last full month unless
  chosen) and `breakdown`. It needs `report.view` and `device.view` at the
  sites it counts, adds up only those, and is downloaded and scheduled like
  any other report. A schedule names no month, so each send covers the month
  before it. There are no prices.

## Rejected
* **Counting from the audit log:** no check-ins in it, so only half a count.
* **Soft-deleting devices:** every query of `devices` would have to leave the
  removed ones out, and a removed device would still have to be remembered
  month by month to say when it was checked in.
* **A count taken at month end:** it misses devices removed during the month,
  and a server that is off at midnight takes none.

## Consequences
* A computer removed and enrolled again in one month, when the server cannot
  tell it is the same computer, counts twice in it.
* A server that is stopped for a whole month records nothing for it.
* Scheduled reports belong to one organization, so one email with every
  organization's counts is downloaded by hand, not scheduled.
