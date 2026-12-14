# Upgrading EasyRMM

Each release is a version tag (`easyrmm-v1.2.3`), a server image
(`ghcr.io/paulmataruso/easyrmm-server:1.2.3`) and a deployment bundle
(`easyrmm-v1.2.3-deploy.tar.gz`) on the GitHub release page. The bundle
holds the Compose file, `setup.sh` and the files they use, in the
repository's layout. An installation from a clone and one from a bundle
upgrade the same way.

## With the updater

On a host where `setup.sh` installed the [updater](updater.md):

```bash
sudo easyrmm-updater check             # what the channel offers, verified
sudo easyrmm-updater upgrade           # the newest; or: upgrade v1.2.3
sudo easyrmm-updater status
```

It verifies the release, backs up, upgrades and checks as this page does
by hand, and when the new version does not start it brings the previous
one back by itself. `sudo easyrmm-updater rollback` undoes a confirmed
upgrade within 24 hours. Read the release notes and decide how agents
follow first, as [below](#before-you-start); the updater takes its own
backup.

The rest of this page is the manual upgrade. Run as root, its `setup.sh`
installs the updater on a host that lacks it. While an updater attempt
runs, `setup.sh` changes nothing and says so: run it again once
`easyrmm-updater status` shows the attempt has ended.

## Before you start

1. **Read the release notes**, the release's section of `CHANGELOG.md`.
   Look for *Security*, *Removed*, and new settings for `.env`.
2. **Back up**, as in [Backup and restore](backup-restore.md). The server
   applies database migrations when it starts, and only forward. To go back
   to the previous release you restore this backup. With Authentik, the
   backup must include Authentik's database and directory, as the guide's
   commands do: a release can bring a newer Authentik, which migrates its
   own database forward too, and without them a restore loses everyone's
   sign-in.
3. **Decide how agents follow.** The new server image carries new agent
   builds, and by default every agent updates itself, a few at a time. To
   try the release on a few devices first, set **Settings → Agent updates**
   to **When asked** before upgrading. See
   [Updating agents](../deployment/agents.md#updating-agents).

## Upgrade

From a clone:

```bash
cd /path/to/easyrmm
git fetch --tags
git checkout easyrmm-v1.2.3
make updater    # optional, needs Go: setup.sh then installs the updater
cd deploy
```

From a bundle, unpack it as root into a directory only root can write,
such as `/opt/easyrmm`, where the [host updater](updater.md) unpacks its
own, and bring the old `.env` across. Everything in a bundle is root's;
`setup.sh` and Compose run from it as root, so no one else may change it:

```bash
sudo install -d -m 0755 /opt/easyrmm
sudo tar -xzf easyrmm-v1.2.3-deploy.tar.gz -C /opt/easyrmm
sudo cp -p /path/to/easyrmm-v1.2.2/deploy/.env /opt/easyrmm/easyrmm-v1.2.3/deploy/.env
cd /opt/easyrmm/easyrmm-v1.2.3/deploy
```

Then, in `deploy/`:

```bash
sudo ./scripts/setup.sh --upgrade
sudo docker compose pull
sudo docker compose up -d
```

A release that needs an earlier one to run first names it in `deploy/upgrade-from`.
`setup.sh --upgrade` refuses to go on, before it changes anything, when the
version that runs is older, and tells you which version to install first. It
asks the running server; with the server stopped, it reads `EASYRMM_VERSION`
from the old `.env`. If it can learn neither, start the installed version and
run it again.

`setup.sh --upgrade` takes every setting from `.env`, so the options you
installed with are not given again and nothing is asked. It keeps `.env`'s
values and secrets, adds secrets the release needs, gives the data
directories, under `.env`'s data root, the owners the release expects, and
issues no Authentik invitation. From a bundle it sets `EASYRMM_VERSION` to
the release's server image; from a clone it leaves it, so set it to the
release you checked out:

```bash
sudo sed -i 's/^EASYRMM_VERSION=.*/EASYRMM_VERSION=1.2.3/' .env
```

It lists settings `.env.example` has that `.env` lacks; copy any you need.

The Compose project is named `easyrmm` whatever the directory, so
`up -d` replaces the running containers. A bundle's `docker-compose.yml`
names the patching engine built for that release, by digest, so the same
`pull` and `up -d` upgrade it too; its database migrations run before it starts
(`easypatch-migrate`). From a clone, `docker compose up -d --build` builds the
engine from the checked-out `easypatch/`. When the server starts, it:
1. applies the release's database migrations, under a lock, before it
   serves anything;
2. rewrites MeshCentral's configuration;
3. starts serving the new agent builds.

## Upgrading to the release with the Hyper-V console gateway

This release adds one service, `guacd` (Apache Guacamole's server, which speaks
RDP for the Hyper-V console; [ADR-0104](../architecture/adr/0104-reaching-a-hyper-v-virtual-machine.md)).
It is the only service that is not on the host's network. It sits alone in a
Docker network of its own that has no route out (no internet, no LAN), with no
published port, a read-only root, no capabilities and a user that is not
root. It listens on its own address in that network only, and the server, on
the host, is the one program that talks to it.

Upgrade as above. Nothing is replaced by hand and no step is added:

* **The console's Upgrade and `easyrmm-updater upgrade`** do all of it.
  `setup.sh --upgrade` adds three settings to `.env`: `EASYRMM_GUACD_SUBNET`,
  `EASYRMM_GUACD_GATEWAY` and `EASYRMM_GUACD_ADDRESS`. It picks a small
  private network (a /29, starting at `172.31.254.0`) that no route of the host
  and no other Docker network meets, and prints which. A subnet already in `.env`
  is kept. The start pulls the image, which the release's manifest names by
  digest and the updater verifies like the others, and brings up `guacd`.
* **By hand**, the commands above do the same: `setup.sh --upgrade`, then
  `docker compose pull` and `docker compose up -d`.
* If `setup.sh` says no private /29 is free, set the three settings in `.env` to
  one that is (the gateway is the network's first address, guacd's the second),
  then run it again.
* A `guacd` that does not start never rolls an upgrade back. Without it only the
  Hyper-V console and the RDP-through-a-host features are unavailable.
* Going back (below) removes it with the rest of the release's services; the
  three settings in `.env` stay and do no harm.

Nothing about guacd is backed up: it keeps no state, and its work files are in
memory.

## Upgrading from rc.15

Collected logs ([Collecting logs](log-collection.md#the-log-store)) were off on
every rc.15 install: its log store was left out of Compose's default services
and had no passwords, so every `/logs` and `/collected-logs` call answered
`503 logs_unavailable`. From the release after rc.15 the log store is a normal service of every
deployment.

* **The console's Upgrade and `easyrmm-updater upgrade`** do all of it:
  `setup.sh --upgrade` adds the three `EASYRMM_LOGS_DB_*_PASSWORD` values to
  `.env` (a value already there is kept), and the start brings up
  `logs-postgres`. The first start makes its roles and database and the server
  migrates it, so the Logs page works a minute later. A store that does not
  start never rolls an upgrade back.
* **By hand**, the commands above do the same: `setup.sh --upgrade`, then
  `docker compose up -d`.
* The store's directory is `<data root>-logs` (`EASYRMM_LOGS_ROOT`), next to the
  data root and not in it, so the updater's backup does not hold it
  ([Backup and restore](backup-restore.md#the-log-store)). Nothing collected
  while it was off exists to carry across; agents collect from now on, and
  read about the last 24 hours when they first report.
* No `COMPOSE_PROFILES` setting is needed or added.

## Check

```bash
sudo docker compose ps                                   # every container healthy
sudo docker compose exec server easyrmm-server version   # 1.2.3
sudo docker compose logs --since 10m server | grep -i error
```

Then sign in. Check that every device's last-seen time has moved on within
about 5 minutes (agents report every minute, but one that could not reach
the server waits up to 5 minutes before it tries again), and that the
audit chain verifies (`GET /api/v1/audit/verify` as a Super
Administrator). The upgrade's downtime raises no offline alert: offline
policies count every device as seen until 5 minutes after the server
starts ([Alerts](alerts.md#restarts-and-upgrades)). If you held agents back, update a few from their device
pages, watch them on **Settings → Agent updates**, then switch back to
**Automatically**.

With passphrase protection, the upgrade restarted the keystore sealed. Open it
under **Settings → Keystore** ([Keystore](keystore.md)). Until then, anything
that opens a secret answers `keystore_not_ready`: restoring an SSH host key,
showing a recovery key, reading a CA backup's password.

## Going back

Migrations do not run backwards, so the previous release cannot run on the
upgraded database. Restore the backup from before the upgrade over the
upgraded deployment, as in
[Restore in place](backup-restore.md#restore-in-place), with the previous
release's files: from a clone, `git checkout` the previous tag once the
deployment is stopped; from a bundle, restore in the previous release's
`deploy/` directory. With Authentik, its database and directory come back
too. Everything done after the backup is lost. The upgraded deployment is
set aside, not deleted, and is the way back if the restore fails.

Going back to a release from before the audit log kept its IDs across
restores (ADR-0062) needs one more step, because that release takes IDs
from the sequence alone and would repeat the ones the newer release used,
and has no `audit restored` to record the restore. Before `down`, stop the
newer server (`docker compose stop server`) and save its head from the
newer release's image:

```bash
docker compose run --rm --no-deps server audit head   # <id>:<hash>
```

After loading the dumps and before starting, in the restored database, one
command does both things the older release cannot: it moves the sequence
past that head and the clock, and it appends `audit_log.restored` through
the older release's own append, naming the saved head as discarded. Give
the saved `<id>:<hash>` (or `<id>:none`) as `saved`:

```bash
docker compose exec -T -u postgres postgres psql -p 15432 -d easyrmm \
  -v ON_ERROR_STOP=1 -v saved='<saved id>:<saved hash>' <<'SQL'
SELECT setval('public.audit_log_id_seq', greatest(split_part(:'saved', ':', 1)::bigint,
    coalesce((SELECT max(id) FROM public.audit_log), 0),
    coalesce(pg_sequence_last_value('public.audit_log_id_seq'::regclass), 0),
    (extract(epoch FROM clock_timestamp()) * 1000000)::bigint), true);
SELECT public.easyrmm_audit_append(now(), 'system', NULL, 'audit restored', NULL, NULL, NULL,
    'audit_log.restored', 'audit_log', '', 'success', NULL, '', jsonb_build_object(
        'detectedBy', 'operator',
        'resumesAfter', (SELECT jsonb_build_object('id', a.id,
            'occurredAt', to_char(a.occurred_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"'),
            'entryHash', encode(a.entry_hash, 'hex')) FROM public.audit_log a ORDER BY a.id DESC LIMIT 1),
        'discarded', jsonb_build_object('lastId', split_part(:'saved', ':', 1)::bigint,
            'entryHash', nullif(split_part(:'saved', ':', 2), 'none')),
        'nothingDiscarded', false,
        'forwarding', (SELECT coalesce(jsonb_agg(jsonb_build_object('destination', host || ':' || port,
            'restoredPosition', last_id)), '[]'::jsonb) FROM public.syslog_destinations WHERE carries_audit)));
SQL
```

The record is in the log and goes to a collector like any restore's. Once
you upgrade again, **Verify integrity** lists it.

Agents that already updated keep the new build until the server tells them
otherwise. With **Automatically**, the restored server puts its own build
back on them.
