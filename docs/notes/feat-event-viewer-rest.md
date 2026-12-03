# Notes for feat/event-viewer-rest (ADR-0068 slices 4 and 6), for the integrator

## Changelog lines

- Event logs: change a Windows log's size, what it does when full, and whether it is on; undo a change; clear a log (ADR-0068). On the
  Event logs tab, pick one log and use the Manage card. Needs `eventlog.manage` (Site Administrators and up); the Security log needs
  `eventlog.clear_security` (Organization Administrators and up, organization-wide role only). Every change asks for step-up and is
  recorded. A clear saves the log to a file on the computer first (30 days), asks for the computer's and the log's names, and needs
  free space of the log's size plus 1 GiB.
- The Security log is only ever set to overwrite events as needed; no log is set to not overwrite on a computer whose "shut down if
  unable to log security audits" policy is on; Application, System and Security cannot be turned off.

## Implementation-status rows

| Item | State |
|---|---|
| ADR-0068 slice 4: `configure`, `undo`, `eventlog.manage`, `eventlog.clear_security`, one change per computer, step-up, Security rules | built, tested (PostgreSQL, agent engine, console); agent proven on the Win11 VM |
| ADR-0068 slice 6: `clear` with backup on the computer, 30-day prune, typed names | built, tested; proven on the Win11 VM against a throwaway classic log |
| Backup upload and download (slice 5 files), `.evtx` export | not built |
| Slice 2 (presets, counts, archives, saved searches, export), slice 3 (collected mode) | not built |
| ADR-0060 "Log cleared" detection naming the `eventlog.clear` record | not built |

## For the integrator

- Migration `90701_eventlog_manage.sql` (renumber): admits the kind `eventlog_manage` in `jobs_kind_check` and `jobs_builtin_kind`. The
  CHECK lists copy the latest list (00115's); if another branch adds a kind, merge the lists.
- `internal/eventrules`: `ManageVersion = 2`, ops `configure`/`undo`/`clear`, `Setting`, result lines `change` and `cleared`.
- Agent: `builtin.eventlog.v2` in `Accepts()`; `winevent.Backend` gained `GetConfig`, `SetConfig`, `Stats`, `BackupDir`, `FreeBytes`,
  `ClearLog` (Windows in `backend_windows_manage.go`).
- Server: `jobs/eventlog_manage.go`; route `POST /api/v1/devices/{id}/eventlog/manage`; `GET /api/v1/job-runs/{id}/eventlog` now
  reads a manage run's result with `eventlog.manage` (it reads the run's kind first). `TestKindsTable` counts four builtin kinds.
- Web: `eventlog/ManageChannel.tsx`, shown in `EventLogTab.tsx`; permission names in `api/types.ts`; audit labels in `StatusBadges.tsx`.
- Docs: `docs/operations/event-log-management.md`, `docs/security/rbac.md`, ADR-0068 amendment.

## Proven where

- Win11 test VM 172.16.0.62, test binary in a temp folder (installed agent untouched): `WorkFolders/Operational` set to 2 MiB archive then
  undone to exactly 1,052,672 bytes / circular / on; Security log: non-overwrite modes refused, unconfirmed shrink refused, a confirmed
  setting applied and put back to 20,971,520 bytes (my first proof run grew it to 64 MiB by mistake, and it was put back); Application
  turn-off refused; missing log reported as not found; a throwaway classic log (`EasyRMMProofLog`, 5 events) cleared with a backup:
  5 events readable in the `.evtx`, SHA-256 equal, folder ACL SYSTEM + Administrators + `NT SERVICE\EventLog`, Windows event 104 written.
  The log was removed with `Remove-EventLog`; its 64 KiB `EasyRMMProofLog.evtx` stays on disk until the Event Log service restarts
  (the service holds it), and the test folder `C:\Users\test\evtest` was removed.
- Not proven on a real computer: a clear of a log over a few MiB, the free-space refusals, a computer with `CrashOnAuditFail` 1 or 2
  (value read was 0), the whole flow through a real server and console (only tests with a stand-in agent), and the Windows ARM64 build.

## Not done / for the owner

- Slices 2, 3 and 5 of ADR-0068 and ADR-0060's detection change. ADR-0068 slice 4 and 6 were marked "built only if the owner wants it":
  they are built on the instruction of the task, not on an owner answer to ADR owner question 2.
