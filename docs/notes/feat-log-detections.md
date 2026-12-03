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

## Not done

* **Group Policy applying audit policy** is not told apart (the GroupPolicy
  Operational log is not collected): those 4719 events alert.
* The rollback behaviour (alerts marked after a restore) and the advisory lock
  of one evaluator; the rows' handled flag lives in the log store and the
  alerts in the main database.
* `logs.forwarding_failing`, `logs.forwarding_recovered` and
  `logs.quota_reached` (slices 6 and 7). `logs.ingest_stopped` and `resumed`
  are one platform notice that opens and resolves.
* The bundle test's burst of failed sign-ins reaching the webhook receiver.
* Searches are kept in the server's memory (a restart forgets them); fairness
  between organizations is first come first served; the Logs page does not show
  EasyRMM's cause on its events (the computer's tab does); no search load test.
* The Linux `linux.file` source and the computers' per-source state view
  belong to the other builder's slices.
