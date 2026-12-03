# feat/audit-across-restores (ADR-0062)

## For the changelog
* Audit record IDs never repeat after a restore. Each ID is the greatest of
  the newest ID plus one, the sequence's last value plus one, and the
  database clock in microseconds. IDs are now 16-digit numbers and not
  consecutive: a collector that stores `id` in 32 bits must widen it.
* The server notices a restored database (a new cluster, or the audit table
  made again) and records `audit_log.restored`, with where the log resumes.
  No record is written into a table a restore is still loading. A server
  does not start on an unfinished restore or a missing identity row.
* New commands: `easyrmm-server audit head`, `audit restored [--discarded
  <id>:<hash>] [--resumes-after <id>] [--force]` and `audit stop-forwarding`.
* Verify integrity lists every restore in the log, in the console and in
  `GET /api/v1/audit/verify` (`restores`).
* The server reports an ID lead over the database clock of more than 5
  minutes (log warning and `audit_log.ids_ahead`, at most daily).
* The backup guide's `pg_restore` commands use `--single-transaction`; the
  guides gain the audit steps for restore in place, a new host, going back,
  snapshots and test restores.
* The updater's rollback moves the sequence past the clock too, and
  `updater.rolled_back` carries `resumesAfter`, `firstAfterId`, `discarded`
  and `forwarding`.
* Fixed: the audit list's `before` cursor failed for IDs over 2^31.

## Proven
Real `pg_dump` and `pg_restore` (through `docker exec`, PostgreSQL 18.6) in
`server/internal/audit/restore_integration_test.go`: restore into the same
database (`--clean --single-transaction`), into a new database in the same
cluster, and into a second cluster; appends refused until the check, one
record from four concurrent checks, IDs above every discarded one, chain
verifies. Appends in a loop through a restore without
`--single-transaction` never land in the restored table. Also: ID order and
concurrency (16 writers), the 2^53 refusal, the lead report, `audit head`
(refused as the runtime role), `audit restored` options, a missing identity
row, an unfinished restore, `audit stop-forwarding`, the updater's SQL
against the real schema, and the console's restore text (page tests).
`make test-db` now starts a second cluster (port 55433) for these tests.

## Not done
* The drill (`scripts/drill`) with an rsyslog receiver, in-place, way back
  and test-restore runs.
* Forwarding tests with loopback collectors across a restore.
* The updater's VM job (needs the updater's machine tests), and the e2e run.
* Going back across this ADR gives only the `setval` step, not an appended
  `audit_log.restored` (see the ADR's implementation notes).
* Owner questions 1 to 4 in the ADR are still open.
* Migration is `90301_`; the orchestrator renumbers it.
