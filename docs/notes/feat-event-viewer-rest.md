# Notes for feat/event-viewer-rest (ADR-0068 slices 2, 3, 4, 5 and 6), for the integrator

## Changelog lines

- Event logs: change a Windows log's size, what it does when full, and whether it is on; undo a change; clear a log (ADR-0068). On the
  Event logs tab, pick one log and use the Manage card. Needs `eventlog.manage` (Site Administrators and up); the Security log needs
  `eventlog.clear_security` (Organization Administrators and up, organization-wide role only). Every change asks for step-up and is
  recorded. A clear saves the log to a file on the computer first (30 days), asks for the computer's and the log's names, and needs
  free space of the log's size plus 1 GiB.
- The Security log is only ever set to overwrite events as needed; no log is set to not overwrite on a computer whose "shut down if
  unable to log security audits" policy is on; Application, System and Security cannot be turned off.
- Event logs, search: presets for common diagnostics, a person's own saved searches (never the text), counts of a filter by provider,
  event ID and level and over time, archived logs listed and searched, and export of the events shown as CSV or JSON lines.
- Event logs, files: a file of the whole filter made on the computer: JSON lines of up to 100,000 events (the server checks it line by
  line and offers JSON lines or CSV), or an `.evtx` with its messages (needs `log.view_sensitive` and step-up). Kept 24 hours, 64 MiB packed
  at most, 10 GiB together unless Super Administrators change it (Settings, General). A cleared log's backup (up to 64 MiB packed) is also
  kept 24 hours for download.
- One tab, two modes: *On the computer* and *Collected* (the Collected logs tab is gone; its link opens the same tab). A collected Windows
  event can be opened on the computer, with the ten minutes either side of it.
- New alert *Log cleared* (critical, no policy): a clear made through EasyRMM opens it, naming the log, the person and the `eventlog.clear`
  audit record.

## Implementation-status rows

| Item | State |
|---|---|
| ADR-0068 slice 4: `configure`, `undo`, `eventlog.manage`, `eventlog.clear_security`, one change per computer, step-up, Security rules | built, tested (PostgreSQL, agent engine, console); agent proven on the Win11 VM |
| ADR-0068 slice 6: `clear` with backup on the computer, 30-day prune, typed names; backup upload and download | built, tested; clear proven on the Win11 VM against a throwaway classic log; the upload and download proven in tests with a stand-in agent |
| ADR-0068 slice 2: presets, counts, archived logs, saved searches, export (CSV, JSON lines) | built, tested (PostgreSQL, agent engine, console); counts, export, archives proven on the Win11 VM |
| ADR-0068 slice 5: `job.files`, staging, background check, storage, limit, purge, `.evtx`, JSON lines | built, tested (PostgreSQL, full stack with the real agent client, agent engine, console); the builtin's files proven on the Win11 VM |
| ADR-0068 slice 3: both modes in one tab, Open on the computer | built, tested (console); not proven against a real collector |
| ADR-0060 *Log cleared* for clears through EasyRMM | built (alert kind `log_cleared`); the 1102/104 detection in the log store is not built (ADR-0060 slice 8) |

## For the integrator

- Migration `92101_eventlog_files_and_searches.sql` (renumber): `eventlog_files`, `eventlog_file_chunks`, `eventlog_saved_searches`. No
  CHECK list to merge: the new operations run under the kind `eventlog_query` (see below) and the alert kind `log_cleared` fits the
  kind regex of migration 00057.
- `internal/eventrules`: ops `summary`, `archives`, `export`, `file` (input version 2, with `ManageVersion`, so `builtin.eventlog.v2`);
  result lines `summary`, `archive`, `file`; `Presets()`; `ValidArchiveName`; `SummaryBucket`.
- `internal/agentproto`: `CapJobFiles` (`job.files`), `PathJobFile`, `FileChunk`, `ValidFileName`. Agent: `Accepts()` lists `job.files`.
- Agent: `agent/winevent/slice2.go` (archives, counts, files, zip), `backend_windows_slice2.go` (`Archives`, `FreeAt`, `ExportLog`,
  archives opened as files with `file://`), `agent/jobs/files.go` (upload after the run, 1 MiB signed chunks, retries), `EASYRMM_JOB_FILES`,
  `Client.UploadFileChunk`.
- Server: `jobs/eventlog_files.go` (staging, attach, check worker, purge, limit), `eventlog_download.go`, `eventlog_saved.go`,
  `agentapi.jobFile` (`POST /api/agent/v1/jobs/{run}/files`), `jobsapi/eventlog_files.go` (presets, saved searches, exports, file
  downloads, `GET/PUT /api/v1/settings/eventlog-files`). `jobs.Service.Run` also checks files and wakes on a result; `Purge` removes
  expired files. `spec.requires` lets a job require more than its kind's own.
- Deviation from the ADR, decided in review: no `eventlog_export` kind. The new operations run under `eventlog_query` (file operations in the
  normal lane, not held behind searches).
- Web: `eventlog/EventlogTools.tsx`, `eventlog/EventLogsTab.tsx`; `api/client.ts` `download()` (second factor for a download); Settings,
  General card; alert text for `log_cleared`. The Collected logs tab is merged into `eventlog` (`DeviceDetailPage`).
- Docs: `docs/operations/event-log-search.md` (new), `event-log-management.md`, `alerts.md`, `backup-restore.md`, `docs/security/rbac.md`,
  PRIVACY.md, ADR-0068 amendment, ADR-0060 note.

## Proven where

- Win11 test VM 172.16.0.62 (this session), test binary in a temporary folder, run as SYSTEM through a scheduled task; the installed agent
  untouched, folder and tasks removed afterwards: a count of System and Application for 7 days (12,467 events, 2 s) and of Application by the
  day; an export part; a file of JSON lines of all 10,455 System events (539 KB, 11 s, longest line 5,993 bytes) and a filtered one (63 events);
  a zipped `.evtx` of System (717 KB with its `LocaleMetaData`) and of one provider (63 KB); an `Archive-System-...evtx` placed in the log folder
  (and removed): listed, searched, counted, exported; an `Archive-Security-...` refused without permission; a name with a path refused; a clear
  of a classic log with its backup zipped for upload (backup access list SYSTEM, Administrators, `NT SERVICE\EventLog`; the folder was removed
  as it did not exist before). `EasyRMMProofLog.evtx` from the last builder **remains**: the Event Log service still holds it (it was re-registered
  and unregistered again; the file cannot be deleted without restarting the service, which the VM rules forbid).
- Tests with a stand-in agent: the whole upload, check, refusal and download path (PostgreSQL); a full stack with the real agent client posting
  signed chunks and the console's endpoints; the alert; the limit and purge.
- Not proven on a real computer: the whole flow through a real server, agent service and console; a file of tens of MiB; a clear of a log over a
  few MiB; the free-space refusals; the Windows ARM64 build; Open on the computer against a real collector's events.

## Not done / for the owner

- The notice at 80% of the files limit (ADR-0053's notices are not built); the settings card says so in words.
- ADR-0060's detection of 1102 and 104 in the log store, and trends from its counts, which need its evaluator.
- The presets' providers and IDs other than the shutdown and bug check ones have not been checked one by one against Microsoft's pages.
- Counts do not use a render context for system values only; they parse each event's XML and format no message.
- The owner of a setting (Group Policy) and free space in the Manage card.
- ADR-0068 slice 4 and 6 were marked "built only if the owner wants it": they are built on the instruction of the task, not on an owner answer to
  ADR owner question 2.
