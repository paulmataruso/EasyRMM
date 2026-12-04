# feat/defender-backup-roles (P5)

Base: `origin/release/1.0.0-rc.14`. No migration was needed (the prefix `968xx_` is unused).

## For the changelog

* **Defender:** a second scan is refused with `409 scan_running` while one is queued or running on the computer (cancel stays allowed). A change to a setting, rule or exclusion that the computer's last read (at most 5 minutes old) says Group Policy, Intune, Defender for Endpoint, Configuration Manager or Tamper Protection owns is refused with `409 managed_by_policy` before a job exists. Fixed: a full scan or custom scan could never be started, because their time limits (24 and 6 hours) were above the 4 hours a job may have; both are now 4 hours, and the catalog refuses a longer limit.
* **Windows Backup:** new Events card on the Backup tab (servers, and desktops under the explanation): the last 7 days of Windows Server Backup's log and File History's error logs, with the time, what happened and the error code, never an event's text. New alert kinds `backup_not_installed`, `backup_event_failed` (a failure in the last day with no success since) and `file_history_failed` (the workstation rule), all off by default. The hourly status read now also runs on a server without the feature.
* **Active Directory:** the server refuses a change sent to a controller that is not the one chosen for its domain (`409 not_chosen_controller`).
* **Linux firewall:** a console action **Remove extra rules** removes the EasyRMM-tagged rules the assigned template no longer holds (nftables, iptables); `POST /devices/{id}/firewall/linux/template/prune`.
* **Print and DNS event alerts:** already built (hourly counts, ADR-0076); nothing to do. The ADR text that said otherwise is marked stale.
* ADR amendments: 0074, 0075, 0076, 0077 (with the File History design written before the build), 0090.

## Proven where

| Item | Proven |
|---|---|
| `scan_running` | PostgreSQL (jobs integration test), unit test of the catalog, Playwright (`defender.spec.ts`) |
| `managed_by_policy` from a snapshot | unit tests of the guards, PostgreSQL (jobs integration test: owned, free, stale read), Playwright |
| Scan time limits | the new catalog check, the PostgreSQL test (it failed before the fix) |
| `not_chosen_controller` | PostgreSQL, two controllers of one domain, with a pin |
| `backup.events` script | **real**: run read-only on the DC 172.16.0.73 (Server 2025) and the domain Windows 11 172.16.0.74; both logs exist and held no events, so only the empty output is kept in `testdata/real` |
| Backup alerts and `ScheduleStates` sweep | PostgreSQL (monitoring evaluator, the sweep) |
| Events panel, Remove extra rules | vitest |
| Prune script | stand-ins for nft in the script's own tests (never touches the real `/etc/easyrmm`; the test removes `mkdir`) |

## Not done, and why

* **A real backup event was never parsed**: the two machines' logs are empty and the ids 4, 5, 19, 49 are still *to confirm* (ADR-0077). The File History level filter is unconfirmed on a computer where File History runs.
* **Workstation `backup_overdue` and "held until a success"**: need File History's last success, for which no event id is documented. Waits for a real desktop with File History on.
* **Event stream with a bookmark, per ADR-0077 section 6**: not built; the hourly windowed read is the mechanism every other module uses (ADR amendment). An alert opens at the next hourly read.
* **Defender Facts `detail`**: deliberately not built (the status snapshot holds the data); ADR-0074 says so.
* **Prune not run on a real firewall**; no lock-out guard (stated in ADR-0090).
* `agent/` was not touched, so no Windows vet was needed.
