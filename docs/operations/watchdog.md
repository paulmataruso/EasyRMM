# The host watchdog

A small program on the host looks at EasyRMM every minute and fixes what it can
([ADR-0097](../architecture/adr/0097-the-host-watchdog.md)). It is part of the
[host updater](updater.md): `easyrmm-updater watchdog`, started by
`easyrmm-watchdog.timer`. `setup.sh` (run as root) and each upgrade install it.
You set it up and read what it did in **Settings > Updates > Watchdog**. No
command on the host is needed.

## What it does

* **A service stays unhealthy.** Docker restarts a container that stops, not one
  that is unhealthy. After 3 minutes unhealthy, the watchdog restarts the service
  (`docker compose restart`). It waits longer after each restart and restarts a
  service at most 3 times an hour. Then it stops and tells you.
* **The host's disk went read-only.** After a disk fault Linux can mount the root
  file system read-only. When it is, and the disk reads fine again, the watchdog
  reboots the host so the file system check runs. It does this at most once in
  6 hours, never twice for one failure, and never while the disk still fails.
* **After an unclean stop**, once PostgreSQL is back, it checks the databases
  with `pg_amcheck` and tells you the result, and whether data checksums are on
  (they are by default from PostgreSQL 18).

It never works while an upgrade, a rollback or `setup.sh` runs, and it touches
only EasyRMM's own containers.

## Telling you

After any of this the console shows a banner on Settings > Updates (Dismiss
clears it), writes an audit record (done by the system, "host watchdog"), and
opens a notice that your notification rules can send by email or a webhook.

## Settings

Three switches, all on by default: restart a service, reboot a read-only host,
check the database. A change reaches the host within a minute or two; the card
says when the host has not applied it yet.

## The heartbeat

When EasyRMM is down, it cannot tell you. Give it the address of a service
outside EasyRMM (for example a Healthchecks.io or Uptime Kuma push address). The
server calls it every minute while it works and its database answers; the service
alerts you when the calls stop. The address can hold a secret, so it is stored
sealed and never shown again. Changing it asks for your authenticator (step-up).
**Test now** calls it once.

## Look at it on the host

```sh
systemctl list-timers easyrmm-watchdog.timer
journalctl -u easyrmm-watchdog.service --since -1h
```

Settings are kept in `/var/lib/easyrmm-updater/watchdog-config.json`; the
console writes them, so do not edit it.
