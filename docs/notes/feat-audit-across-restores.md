# feat/audit-across-restores (ADR-0062)

## For the changelog
* Audit record IDs never repeat after a restore. Each ID is the greatest of
  the newest ID plus one, the sequence's last value plus one, and the
  database clock in microseconds. IDs are now 16-digit numbers and not
  consecutive: a collector that stores `id` in 32 bits must widen it.
* The server notices a restored database (a new cluster, or the audit table
  made again) and records `audit_log.restored`, with where the log resumes.
  No record is written into a table a restore is still loading. A server
  does not start on an unfinished restore. With a missing identity row it
  starts restricted (below).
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
* **Restricted state.** A missing audit identity row no longer stops the
  server with a host command to run. The server starts, writes no audit
  record (changes that need one fail with `audit_restricted`, 503; the
  sign-in records go to the server's log only) and holds audit
  forwarding. **Settings, Audit log** shows a banner; a super
  administrator, after step-up, presses *Record the restore* with the
  options of `audit restored` (last record of the old server, resumes
  after, force) and *Turn audit forwarding off*. New API:
  `GET /api/v1/audit/state`, `POST /api/v1/audit/restored`. The commands
  stay.
* `audit stop-forwarding` now makes the start-time check first: on a
  restore into a new cluster it used to fail, because its own record was
  refused until the restore was recorded.
* The guide for going back to a release from before this change is one
  `psql` command that moves the sequence and appends `audit_log.restored`
  through the older release's append.
* The audit list names `audit_log.restored`, `audit_log.ids_ahead` and
  `updater.rolled_back` in words, and has an *Audit log* area filter.
* The drill follows the guide's new steps and checks what an rsyslog
  receiver holds across a restore.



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

Added with this change, all on 2026-12-03 on the build machine (PostgreSQL
18.6 in Docker, no Windows or real host):
* **Forwarding across real restores**
  (`auditfwd/restore_integration_test.go`): loopback collector, dump and
  restore into a second cluster. Copies (same `id`, `entryHash`,
  `prevHash`), then the restore record, then new records; no `id` with two
  hashes; the lost host's records are between `resumesAfter` and the
  restore record; `audit stop-forwarding` before the start sends nothing;
  a restricted log holds forwarding.
* **The restricted state over HTTP** (`app/audit_restricted_http_integration_test.go`):
  the real server's routes with the row deleted: state, refused records,
  sign-in still works and is not written, forwarding held, 403 for an
  organization administrator, step-up required, each option's refusal,
  success with the restore record, forwarding turned off, chain intact,
  409 the second time. Unit test of the logger; page tests of the banner
  and the dialog (a refusal on its field, the body sent, a non-super
  administrator sees no button).
* **The going-back step** (`audit/going_back_integration_test.go`): the
  command is read from `upgrading.md` and run with `psql` against a
  database with the older function. It found that the older function
  refuses a null target; the guide now gives `''`.
* **e2e** (`make e2e` setup, `console.spec.ts`, 23 tests on the real
  server and the stand-in engine): `audit restored --resumes-after` with the
  run's own settings, then Verify integrity lists the restore in words,
  chain intact, record in the list.

## Not done
* **The drill has not run.** The rsyslog receiver, the in-place and
  way-back audit steps and `--test-restore` are written (`bash -n` and
  shellcheck pass) but it builds the full stack and needs root and its
  ports; not run on this machine. The Go tests cover the same
  collector facts, with copies.
* **The updater's VM test has not run and is not extended.** `make
  test-vm-updater` exists and qemu is installed, but there is no KVM
  here (emulated: more than 16 hours). The receiver and the shared-field
  checks the ADR lists for it are not added.
* **No UI for `audit stop-forwarding` after a detected restore.** The
  console offers it only for the restricted case. A restore into a new
  cluster starts forwarding within seconds of the start, so for a test of
  a backup the command before the start remains (the guide says so). A
  hold after every detected restore was not built: it would stop
  forwarding silently after a real restore. Owner decision.
* A server whose log is restricted and whose administrator is not yet
  enrolled for two-factor cannot enroll (`auth.mfa_enroll` is refused).
* The commands do not tell a running restricted server: it needs a restart
  after `audit restored` on the host.
* Owner questions 1 to 4 in the ADR are still open.
* Migration is `90301_`; the orchestrator renumbers it. This work adds none.
