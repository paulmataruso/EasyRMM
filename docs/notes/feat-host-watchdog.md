# feat/host-watchdog (ADR-0097)

Branch `feat/host-watchdog`, from `origin/release/1.0.0-rc.14`. Migration `96301_host_watchdog.sql` (the orchestrator renumbers it).

## For the changelog
* New: a host watchdog. A run every minute beside the updater (`easyrmm-updater watchdog`, `easyrmm-watchdog.timer`, installed by `setup.sh` and by upgrades):
  * restarts a service unhealthy for 3 minutes (backoff, 3 an hour, then it stops and reports);
  * reboots a host whose root filesystem is read-only once the disk reads back (once in 6 hours, never twice for one failure, never while the disk fails to read);
  * runs `pg_amcheck` after an unclean stop and reports it, with whether data checksums are on.
* New: Settings > Updates > Watchdog card (a switch for each action, all on by default; the last events; the heartbeat address with step-up and a test), and a banner for unacknowledged recoveries. Events get an audit record done by the system, a platform notice for the notification channels, and a row.
* New: an optional heartbeat ("dead man's switch") address, called every minute by the server.
* Docs: `docs/operations/watchdog.md`, ADR-0097.

## Proven
* Unit tests with a fake clock and fake Docker, mounts, disk and reboot (`updater/internal/host/watchdog_test.go`): timing, backoff and cap, lock and hold, every reboot guard, post-boot reporting, the console's settings, units installed by an upgrade.
* Drill `scripts/drill/watchdog.sh`, run here: a real Compose project of its own, a service made unhealthy, restarted by `docker compose restart` after the fake clock passes 3 minutes, healthy again, the other service untouched. No other stack touched.
* Integration tests (real PostgreSQL) of `server/internal/hostwatchdog`: import once, audit by the system with no user, notices, banner and acknowledge, settings filed and reconciled, heartbeat sealed, step-up, redacted errors, routes. 80% coverage; floor 70 added to `check-coverage.sh`.
* `pg_amcheck --all --install-missing` and `SHOW data_checksums` (`on`) run by hand in the pinned `postgres:18.6-alpine3.24` image.
* Vitest for the card and the banner.

## Not proven / not done
* The reboot on a real read-only disk was never run (no drill can make a real disk fail); its decisions are tested with fakes only.
* `pg_amcheck` through `docker compose exec` on a real deployment: not run through the updater; the exec path is tested with a fake runner.
* If the state file cannot be written on a read-only disk, the console learns of the reboot from the kernel log of the new boot, not from the watchdog's own reason (ADR-0097, known limit).
* The heartbeat is not drilled against a real external service.
* No Playwright e2e spec for the card.
