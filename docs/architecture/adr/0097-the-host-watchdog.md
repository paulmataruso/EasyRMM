# ADR-0097: The host watchdog

* Status: Accepted (2026-12-04). Implemented; the drill in
  `scripts/drill/watchdog.sh` proves the restart on real Docker, the rest is
  proven in unit and integration tests ([Testing](#testing)).
* Builds on: [ADR-0052](0052-the-host-updater.md) (the updater: its lock, its
  state and status directories, its requests), [ADR-0053](0053-one-notification-sender.md)
  (notices and channels) and [ADR-0007](0007-hash-chained-audit-log.md) (the audit log).
* Prompted by the outage on the owner's host (2026-12-04), below.

## Context
A power outage made the host VM's disk stop answering for a few minutes. ext4
put the root filesystem into emergency read-only mode. Every container but
PostgreSQL and the keystore went unhealthy (the server answered 503, MeshCentral
refused connections) and stayed that way: Docker's `unless-stopped` restarts a
container that *exits*, never one that is *unhealthy*. Nothing told anyone,
because the server that sends alerts was itself down. A manual reboot fixed it:
`fsck` cleared an orphan inode, and PostgreSQL replayed its WAL cleanly.

Three gaps: nothing restarts an unhealthy service, nothing reboots a host whose
disk recovered but whose filesystem stayed read-only, and nothing outside the
server tells anyone it is down.

## Decision

### One program, beside the updater
The watchdog is `easyrmm-updater watchdog`: the updater's binary, as root, run
once a minute by `easyrmm-watchdog.timer` (also two minutes after boot). One
binary means one install path: `setup.sh` installs the two units with the
updater, and an upgrade installs them from the new bundle, as it does the
updater's own units (`Install.replaceFrom`, and a bundle from before them
installs none). The service does not require Docker, so it still looks at the
disk when Docker is down.

It shares the updater's **lock** (`/var/lib/easyrmm-updater/lock`): it acts only
while it holds it, and it skips the run when an upgrade, a rollback or
`setup.sh` holds it, and while the **hold file** exists (the server is held on
purpose). The integrity check (below) takes the lock only to find it free and
runs outside it, so a long check never blocks an upgrade.

Its memory is `<state dir>/watchdog.json` (root, 0600). What the console shows
is `watchdog.json` in the **status directory** (root, 0644, the same read-only
mount the server already has): the settings in force, whether the root
filesystem is read-only, and the last 50 events. It is written at every run, so
its `updated` time says the watchdog is alive.

### 1. Unhealthy containers
Only containers of the Compose project `easyrmm` *whose working directory is the
deployment's* are looked at, so no other stack on the host is touched. A service
that stays `unhealthy` for **3 minutes** is restarted with
`docker compose restart <service>` (the database and the keystore first). Each
restart of a service waits twice as long as the one before (5, 10 minutes), and
**at most 3 restarts an hour**; then the watchdog stops, reports once
(`service_gave_up`), and does not try again until the service has been healthy.
A service that is not running (exited, restarting) is Docker's to deal with.

### 2. A read-only root filesystem
Detected by the mount options of `/` (`ro`, `emergency_ro`) or by a write probe
that fails with `EROFS` (a write that fails with another error is a failing
disk, not a read-only one, and is only logged). The watchdog reboots the host
(`systemctl reboot`) only when **all** of these hold:

* the disk reads back fine twice in a row (a read of files the kernel is told
  to drop from its cache first, bounded to 15 seconds each): never while it
  still fails to read;
* the host has been up for at least 6 hours, and the state file does not show a
  reboot the watchdog asked for in the last 6 hours;
* no reboot was asked for in this boot: a marker in `/run`, which a reboot
  empties, so one failure never gets a second reboot even when the state file
  cannot be written;
* the switch is on.

The reason is written to the state file before the reboot. On a read-only disk
that write fails, so the guards above do not depend on it: the uptime and the
marker are stateless. After the reboot the watchdog notices the new boot ID and
tells what it knows: the reason if the state file got it, and otherwise what
the kernel log of the new boot says (ext4's "recovery complete" and orphan
cleanup lines). *Known limit:* if the write failed, the console is told that the
host restarted without a clean stop, with the kernel's lines, rather than the
watchdog's own reason.

### 3. After an unclean stop
When a new boot shows an unclean stop (the watchdog rebooted the host, or the
kernel log shows a journal recovery) and PostgreSQL is healthy again, the
watchdog runs `pg_amcheck --all` (with `--install-missing`, which only adds the
`amcheck` extension) inside the `postgres` container, as the `postgres` user, over
the local socket, and reads `SHOW data_checksums`. It runs once for that boot,
is tried again each minute for up to 10 runs while PostgreSQL is not ready, is
bounded to 20 minutes, and reports `integrity_ok` or `integrity_failed` (critical,
with the end of the output). Data checksums are on by default from PostgreSQL 18
(confirmed on the pinned image, `postgres:18.7-alpine3.24`: `SHOW data_checksums`
is `on`, and `pg_amcheck --all` runs clean on it); a database first created by
an older major version may have them off, so the check reports what it found,
and the console shows it.

### 4. Telling people
Events are the watchdog's; the server imports them (every 30 seconds, from
`watchdog.json` in the status directory; the file stays readable, and the server
catches up, when the server was down meanwhile). For each new event:

* a row in `host_watchdog_events` (one per event ID), pruned after 90 days;
* an **audit record**, action `host_watchdog.<kind>`, whose actor is the
  system, labelled "host watchdog", with no user;
* for a recovery that is more than information, a **platform notice**
  (`host_watchdog`) that notification rules on notices send through the existing
  channels. An event more than 24 hours old when it is first imported (a new or
  restored database) is recorded, not announced;
* a **banner** on Settings > Updates listing the recoveries nobody has
  acknowledged, with Dismiss, which acknowledges them, resolves their notices and
  is audited.

The kinds: `service_restarted`, `service_restart_failed`, `service_gave_up`,
`readonly_detected`, `reboot_blocked` (with the reason, once for each reason),
`reboot_requested`, `host_restarted`, `integrity_ok`, `integrity_failed`.

**The heartbeat** ("dead man's switch"): an optional web address, set in the
console, that the server calls with `GET` every minute while its database
answers (a server that cannot reach its database is down, and the service
outside must notice). A service such as Healthchecks or Uptime Kuma alerts when
the calls stop, which is the one alert that works when EasyRMM is down. The
address can hold a secret, so it is sealed in the database, never shown again
(only its host), never written to the audit log or to an error message, and
saving or clearing it needs a step-up. The connection refuses link-local and
cloud-metadata addresses (`netguard`, as for other configured integrations);
http and https only, no user name in it, at most 3 redirects, 10 seconds.

### 5. The console
Settings > Updates gets a **Watchdog** card: a switch for each action, the last
events, the heartbeat address with a test, and when the watchdog last ran. The
settings live in the database (`host_watchdog_settings`) and reach the host the
way the updater's other console requests do: the server files a
`watchdog-config` request, the updater's path unit runs
`easyrmm-updater requests`, which writes `<state dir>/watchdog-config.json`.
The watchdog reports the switches it has in force, and the server files the
request again (at most every 2 minutes) while they differ from the settings, so
a lost request, a host set up again, or a watchdog installed after the settings
were made all converge. **No host command is needed** for any of it.

**Both actions default on** (the restart of a service, and the reboot of a
read-only host; so does the database check): decided in review. A host with no
settings file has all three on.

### What it does not do
It does not repair a failing disk, restart services Docker has stopped on
purpose, reboot more than once in 6 hours, or touch another Compose project. It
does not replace monitoring of the host from outside; the heartbeat is the
hook for that.

## Testing
* Unit tests of the decisions with a fake clock and fake Docker, mount, disk
  and reboot readers (`updater/internal/host/watchdog_test.go`): the 3 minutes,
  the backoff and the cap, the lock and the hold, each reboot guard, the
  unclean-stop check, the console's settings, the parsers.
* A drill with a real Compose project of its own
  (`scripts/drill/watchdog.sh`): a service made unhealthy is restarted after the
  fake clock passes 3 minutes, comes back healthy, and the project's other
  service is not touched.
* Integration tests of the server side (`server/internal/hostwatchdog`):
  import once, audit by the system, notices, banner and acknowledge, settings
  filed and reconciled, the heartbeat set (step-up), called, redacted and
  cleared, and the routes' permissions. Vitest for the card and the banner.
* Not proven on a real machine: the reboot on a read-only disk (no drill reads
  a real disk fail), and `pg_amcheck` through `docker compose exec` on a
  deployment (run by hand on the pinned image, not through the updater).
