# ADR-0060 slices 8 and 9 (branch `feat/log-detections`)

Branched from `feat/log-collection-rest` with `feat/event-viewer-rest` merged
in (clean merge; the event viewer tab's tests needed the trends route added).
Migrations: `server/migrations/94802_log_policies.sql` (main database),
`server/internal/logstore/migrations/94801_log_detections_all.sql` (log store).

## For the changelog

* **Log detections** (slice 8). Eleven built-in detections over the collected
  logs (log cleared, audit policy changed, malware found, protection turned
  off, Tamper Protection blocked a change, privileged group changed, failed
  sign-ins, sudo refused, account created, account locked out, service
  installed) are alert policies of a new kind, **Log detection**, shared
  defaults on or off as ADR-0060's table says. Failed sign-ins counts by the
  events' own times (20 in 10 minutes by default). An alert counts further
  matches and resolves by itself after 7 days with none ("No match for 7
  days"). Policies are added in the console like every other policy; the
  notification rules can filter on the condition and on the detection.
* **One evaluator.** The event viewer's log-cleared worker and table are folded
  in: `logdetect` is the evaluator, `log_detections` the one table (now every
  detection's matches, kept 30 days after they are handled). A log cleared
  still opens an alert for each clear and names who cleared it; it now belongs
  to the shared *Log cleared* policy, so it can be turned off or adjusted.
* **EasyRMM's own changes open no alert**: audit policy changes made by
  Configure logging (the agent now tells the server each change and its time,
  no values) and by a hardening run of `audit`, and Defender protection changes
  of a hardening run of `defender`, are marked with their cause, and the logs
  show "Made by EasyRMM: ...".
* A platform notice, *Collected logs are not being stored*, while the log
  store does not answer.
* **The Logs page** (slice 9): a search of every computer the person may read,
  by time, organization, site, device, source, level, codes, user, address,
  process, file hash, service or task and text, with the tree on the left;
  summary lines from templates for the Windows event IDs the console knows;
  background searches (more than 10 seconds), listed in *Your searches* with
  their progress, kept an hour; two at once for each person; CSV and JSON
  lines export of up to 100,000 events (audited, formula-safe). Searches and
  exports share one pool of workers and a 512 MiB budget.

## Proven, and where

Only in tests, on disposable PostgreSQL (integration tag) and in jsdom:

* `logdetections` unit tests (every matcher, 100% of statements).
* Integration: ingest records matches (one row per clear, a row a minute for
  the others, a changes-only batch); the evaluator (log cleared once each,
  policy off or out of scope opens nothing, counted windows including a late
  batch, sticky counting, expiry, no event field in an alert, EasyRMM's own
  changes explained with a cause shown by the read, the store notice);
  `log` policy validation, the seeded list, alerts surviving the evaluation of
  measurements and resolving on a changed condition; the fleet search (scope,
  organization, site and sensitive handling, every filter, limits, audit per
  organization, owner-only results, export, cancellation); the pool (workers,
  memory budget, waiters giving up) under `-race`; the per-person limit and
  the hour's expiry.
* Console tests: the policy dialog for the kind, the Logs page (search,
  scope, background progress, your searches, errors), summaries, the nav
  section, the notification rule's detection list.

No Windows or Linux computer produced a 4719, 1102 or CONFIG_CHANGE here:
**the matchers are written from Microsoft Learn's and auditd's documentation**
and the collector's field names (`TargetSid`, `identifier`), and must be
checked against real events (the Linux `sshd`, `sudo`, `gpasswd` message forms
in particular). The agent's change report is unit tested; the Windows build is
`go vet`-clean, not run. No search was timed on the owner's host.

## Built after the merge with `feat/log-collection-rest` (this branch carries all of ADR-0060 from here)

Migrations: main `95401_log_evaluator`, `95403_syslog_approved_prefixes`,
`95404_log_space_settings`, `95405_log_purges`; log store `95402_log_detection_replay`,
`95403_log_purge_scope`.

### For the changelog

* **Group Policy's audit changes are EasyRMM's own** when EasyRMM edited a Group Policy
  object with audit settings in the computer's organization within the last three hours: the
  4719 is explained and opens no alert.
* **After a rollback** the evaluator evaluates again the matches whose alerts the restored main
  database no longer holds, and marks those alerts replayed; nobody is notified again. One
  server evaluates at a time (an advisory lock in the log store).
* `logs.quota_reached`: an audit row and a notice in the organization, once a day for each
  organization that passes a daily limit (device or organization).
* **The Logs page shows the cause** ("Made by EasyRMM") on events EasyRMM explained.
* **The Windows install card** proposes a one-day approval token, saying why (what Configure
  logging leaves in the computer's own logs).
* **Priority sources have their effect**: sealed first, dropped last when the spool is full.
* **The store stops before the disk fills**: free-space floor (10 GiB or 5%, plus twice the main
  database when the disk is shared), a size cap, an organization's share past 90%, `503
  logs_full` to agents, a platform notice, a Disk card in Settings, Log settings, the ballast
  (`setup.sh` writes it, best effort; the card warns when it is missing). The server needs the
  logs directory mounted read-only (`EASYRMM_LOGS_ROOT_PATH`; compose does it).
* **Logs of a deleted organization or site are purged** ten minutes after, from triggers and a
  worker; **orphaned logs** are shown to super administrators and purged only on request.
* **Organizations' own syslog destinations follow ADR-0053's address policy** (`addrpolicy`):
  approvals name the addresses they cover; the server itself, loopback and reserved ranges can
  never be a destination. The address policy's environment (interfaces, routes, names) is now
  refreshed every minute (it was read once at start).
* The two `setup.sh` flags only set the first value of `logs.collect` and `logs.configure`;
  both are changed on the Agent settings pages (nothing is settable only by the flag).

### Proven, and where

* Integration on PostgreSQL 18.6: the Group Policy explanation, the lock between two
  evaluators, the rollback replay (alerts deleted and the position reset, a position past the
  store), a replayed alert opening an incident and telling no channel (`notify`), the quota
  report (the 256 MiB device-quota test ran on a database with 1 GiB of shared memory and
  fsync off: it passes there in about 70 seconds), the fleet search naming causes, the disk
  guard (floor, reserve, cap, share, unreadable disk) against a fake disk, the log settings
  API with cap and share, purges of deleted scopes and orphaned logs, the address policy on
  organizations' destinations (unit and the API).
* Unit: spool eviction and ordering by priority, the policy's priority, `DiskSpace` and the
  floor. `setup.sh`'s ballast function was run on a scratch directory (the warning path and
  the write path with a small size); the real 2 GiB write was not run here.
* Console (jsdom): the cause on the Logs page, the install card's proposal, the Disk card,
  cap and share fields, orphaned rows and their purge.
* **Nothing ran on a real Windows or Linux computer or on the owner's host.** The Group Policy
  matcher is written from the audit log's own shape and was not seen against a real GPO
  applied to a computer.

## Not done

* **The counts while collection is off.** They need the collector to run while `logs.collect`
  is off, which the rule that turning it off removes the collector forbids, a counting mode,
  a status endpoint for the agent, a table and the Settings view. It needs a decision on that
  rule first.
* **Sending priority sources first** (two streams per device; today one sequence per device in
  the store's `log_streams`).
* **The bundle test's receivers** (the syslog receiver, the namespace receiver for an
  organization's destination, the webhook burst). The bundle test needs sudo, the .NET SDK and
  a Debian machine in Docker; it was not run here, and an unrun test was not added to CI.
* The move dialog's offer of a purge, and the seven days an administrator's request waits.
* The rolled-back store case is approximate (see the ADR): a store restored from an older
  backup can count a match twice into an existing alert.
* The updater's estimate of the data root is not read for the floor on a shared disk; twice the
  main database is used.
* Searches are kept in the server's memory (a restart forgets them); fairness between
  organizations is first come first served; no search load test; no search was timed on the
  owner's host.
* The Linux `linux.file` source's state view and a status view of what Configure logging did
  belong to slice 4 and 5 and are not built.
