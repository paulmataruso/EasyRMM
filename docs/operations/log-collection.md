# Collecting and configuring logs

EasyRMM can set up a computer's own logging, and collect the logs that matter
for security into the log store. The design is in
[ADR-0060](../architecture/adr/0060-collecting-logs.md).

## Two switches

Both are agent settings (Settings, then the agent settings editor, at the
platform, an organization, a site or one device). Each is 1 (on) or 0 (off).
Nothing happens on a computer until the server sends a value.

| Setting | What it does | Default |
|---|---|---|
| `logs.configure` | The agent sets the computer's own logging. Nothing leaves the computer for it. | not set: nothing is configured |
| `logs.collect` | The agent starts the collector and uploads logs. Turning it off removes the collector and deletes what it had not sent. | not set: nothing is collected |
| `logs.command_lines` | Record each process's command line in Windows' Security log (event 4688). Used only where `logs.configure` is on. | 1 |
| `logs.domain_controllers` | Let Configure logging set audit policy on domain controllers. | 0 |

Turning `logs.configure` off puts back what was changed.

**When collection starts.** The agent reads `logs.collect` from the settings the
server sends with its heartbeats, and looks at the switch again every minute, so
turning it on in the console starts collection within a minute or two without
restarting the agent. **On Linux** it installs and starts the collector then,
and the first logs arrive within a few minutes. **On Windows** it installs and
starts the collector service the same way (see "The Windows collector", below).
If the collector cannot be installed, the device's **Logs** tab says so in a
warning, "Nothing is collected from this computer", with the reason; the
warning is not shown while the collector runs.

Every switch is set in the web UI, on the **Agent settings** pages (Settings
for the platform, and an organization's, a site's or a device's own page): a
switch shows as On or Off with a checkbox. `setup.sh` is not the only way to
set any of them: its two flags (`--no-collect-logs`, `--no-configure-logging`)
only choose the first value of `logs.collect` and `logs.configure`, and both are
changed there like any other setting.

**Installing on Windows.** The Add devices page proposes an approval token that
expires in one day ("Use a one-day approval token"). A computer that configures
logging keeps command lines and scripts in its own logs, and an install
command's token can be in one; a token that waits for approval and has lapsed
enrolls nothing you have not seen.

**New installs.** `setup.sh` turns on both `logs.configure` and `logs.collect`
unless it is given `--no-configure-logging` or `--no-collect-logs`. It writes
the choice to `.env` as `EASYRMM_LOGS_INITIAL` (`collect`, `configure`, both
with a comma, or `none`). The server applies it once, when the platform's two
switches were never set; from then on the console owns them, and a changed
`.env` value does nothing. **Upgrades** have no initial value: nothing is
configured or collected until a super administrator turns the switches on.
The log store itself is on after every upgrade from rc.15
([Upgrading from rc.15](upgrading.md#upgrading-from-rc15)).

## The log store

Collected logs are kept in a PostgreSQL database of their own, the log store
(`logs-postgres` in Compose), outside the data root. It is on in every
installation: `setup.sh`, on a new install and on `--upgrade`, makes its three
passwords in `.env` (`EASYRMM_LOGS_DB_*_PASSWORD`), and `docker compose up -d`
starts it and the server migrates it. There is no switch and no step at the
host. A password already in `.env` is kept, and a second `setup.sh --upgrade`
changes nothing.

If the store is down, EasyRMM goes on without collected logs: the Logs page
says the store is not available ([Logs page](logs-page.md#troubleshooting)),
and an upgrade is never rolled back over it. **Keep `.env`**: the passwords
apply when the store's directory is first made, and a new `.env` cannot open an
old store. To use another PostgreSQL server, set `EASYRMM_LOGS_DATABASE_URL`
and `EASYRMM_LOGS_DATABASE_MIGRATION_URL` in `.env`
([Docker](../deployment/docker.md)).

The updater does not back the store up; see
[Backup and restore](backup-restore.md#the-log-store).

## What Configure logging changes

It only raises values and records each change in `logging.json` in the agent's
state folder, so that it can put back exactly what it set. If a value was
changed by someone else since, it is left and reported.

**Windows**

* Audit policy: the subcategories of the table in the ADR (the settings of
  Microsoft's baselines), only raised. Domain controllers are left alone
  unless `logs.domain_controllers` is on.
* `SCENoApplyLegacyAuditPolicy`, so that subcategories override categories.
* Command lines in process creation events (`logs.command_lines`). Where this
  is on, the Security log holds the arguments of every process, EasyRMM's jobs
  included, for the computer's administrators and Event Log Readers.
* Script block logging for Windows PowerShell and PowerShell 7.
* Log sizes: Security at least 1,024,000 KB (not raised with under 10 GiB free
  on the system disk), System, Application and the PowerShell logs at least
  65,536 KB. A log that does not overwrite as needed is reported, not changed.

**Linux**

* A persistent journal (`/var/log/journal`) where journald's `Storage` is
  `auto` or not set. An explicit `volatile` or `none` is left and reported.
* auditd, installed from the distribution if missing (not in containers).
* `/etc/audit/rules.d/60-easyrmm-logs.rules`, generated for the computer and
  keyed `easyrmm-logs-*`: identity files, sudoers, SSH and PAM configuration,
  time, kernel modules, mounts, cron, systemd units, `ld.so.preload`, root's
  SSH keys, audit's own configuration, privileged commands, commands people
  run, and commands run by the jobs' user. The rules are loaded with
  `augenrules --load` and each key's count is checked; if any rule is missing
  the file is removed and the previous rules are loaded again. Where the audit
  rules are immutable the file is written and loads at the next restart.

## Who owns a setting

Owners win. Before it writes, Configure logging asks the one ownership reader
that hardening also uses (ADR-0054) who holds each audit subcategory and each
registry value it would set, and for each log's access list. The answer is one
of three:

* **An owner** (Group Policy, with the policy's name; Tamper Protection; another
  security product): the value is never written; the agent log shows it as
  *managed elsewhere* and who holds it.
* **None**: it may be set, and the value before is recorded for undo. This holds
  on a domain member too: audit policy no owner holds is set.
* **Cannot tell**, with a reason (for example a Group Policy with its record
  turned off, or an MDM): the value is *check only*, compared and never written.

Where the reader cannot run (it needs an administrator and Full Language Mode),
a domain member's audit policy is check only, as before the reader.

## Who can read the logs on the computer

Configure logging gives the collector's account (`NT SERVICE\easyrmm-collect`,
whose SID is the same on every computer) read access to each channel it
collects, by adding it to the channel's access list (`wevtutil sl /ca:`), with no
group change anywhere, domain controllers included. The list before is recorded
for undo. Where Group Policy's "Configure log access" holds a channel's list,
it is never changed: the channel is collected only if the list already grants
the collector's SID, and otherwise the console says to add that SID to the
policy. The two PowerShell Operational logs and the classic Windows PowerShell
log also lose every other reader's read right but SYSTEM, Administrators, Event
Log Readers and the collector's: script blocks hold whatever secrets scripts do.
Write rights are not changed.

## Undo

Turning `logs.configure` off, or `easyrmm-agent uninstall`, puts back every
recorded value that still has what was set. The persistent journal stays,
since removing it would delete the logs kept since: remove it with
`rm -r /var/log/journal` and `systemctl restart systemd-journald`.

auditd is shared with Linux hardening. Whichever feature installs it writes
`/var/lib/easyrmm/auditd-installed` in the same form (the packages it added, as
`name/version/time`), and whichever removes the last of the two features' rules
files removes those packages and the file, if no other rules file is left in
`/etc/audit/rules.d/` but the package's own and unchanged ones, and removing the
packages removes nothing else. An auditd that was there before is never removed.

## The Windows collector

On Windows the collector is a service of its own, **EasyRMM Log Collector**
(`easyrmm-collect`). You do not install it. When `logs.collect` is on for a
computer, the agent makes it within a minute or two, with no agent restart: it
installs the service, gives it read access to the logs, and starts it. When
`logs.collect` is turned off, or the agent is removed (with the MSI too), the
agent stops and deletes the service, puts the log access lists back and deletes
what the collector had not sent.

* **Account.** The service runs as `NT SERVICE\easyrmm-collect`, a virtual
  account with no password and no rights but what is given to it. It is not
  SYSTEM. It reads a log only where that log's access list allows it, which
  the agent arranges ("Who can read the logs on the computer", above, whether
  or not `logs.configure` is on).
* **The program.** The service runs the agent's own program, in the agent's
  program folder, which only SYSTEM and administrators can open. The agent
  gives the service's account read and execute on that folder (nothing more: no
  write, no delete), before it installs the service, and takes it back when it
  removes the service.
* **Its folder.** `C:\ProgramData\EasyRMM\Collect` holds the events it has read
  until the agent has sent them. Only administrators and the service can open
  it. The agent's own settings and key are in another folder the service
  cannot read. The service writes its own messages to `collector.log` there.
* **Position.** It remembers the last event it read in each log. After a
  restart, a reboot or an update it goes on from there: nothing is lost and
  nothing is read twice. Events written while it was stopped are read when it
  starts. If a log is cleared, it is read again from its start.
* **Updates.** After the agent updates itself, it restarts the collector so
  that both run the same version.
* **Limits.** About a fifth of one processor and 256 MiB of memory, at low
  priority; the same size and rate limits as on Linux. A log that does not exist
  on the computer (Sysmon, PowerShell 7, Remote Desktop's, Hyper-V's) is skipped.
* **Status.** The device's Collected logs tab shows the collector's sources and
  delays. A collector service that is not running while collection is on shows
  as a failing reader named `service:easyrmm-collect`; the agent starts it
  again within a minute, and says in the agent log why it could not.
* **Limits of the sandbox.** There is no Windows Filtering Platform filter that
  blocks the service's network access. The service's code opens no network
  connection, but Windows does not stop it from trying.

## Where to see what it did

The agent writes each change, and each setting it left and why, to the
device's agent log (device page, Logs).

## What is collected

Each source keeps only its security-relevant part (the "default filter"); the
computer's own log keeps the rest. A channel that is not on the computer
(Sysmon, PowerShell 7, Remote Desktop's logs) is skipped and looked for again
every ten minutes.

| Source | Where | Kept |
|---|---|---|
| `windows.security` | Security | Log cleared (1102) and the events of the audit table. Sign-ins of system accounts, services and computer accounts are left out |
| `windows.system` | System | Errors and worse; log cleared, restarts, service changes (104, 1074, 6005, 6006, 6008, 7040, 7045) |
| `windows.application` | Application | Errors and worse; programs installed and removed |
| `windows.defender` | Defender Operational | Detections and actions, failed scans, protection changed or off |
| `windows.powershell` | PowerShell and PowerShell 7 Operational | Script blocks (4104) |
| `windows.sysmon` | Sysmon Operational | Everything but network connections, image loads, process access and DNS queries |
| `windows.rdp` | Terminal Services logs | 21, 23, 24, 25, 39, 40, 1149 |
| `windows.wmi` | WMI-Activity Operational | 5861 (permanent WMI subscriptions) |
| `windows.hyperv` | Hyper-V VMMS and Worker Admin logs, only on a Hyper-V host | Warnings and worse, and 18560 and 18590 (a virtual machine reset or a guest fatal error) |
| `linux.auth` | journal | Everything from sshd, sudo, su, login, PAM and the account tools |
| `linux.audit` | auditd's log | Records with an EasyRMM key, commands (EXECVE), sign-ins, accounts, audit configuration, SELinux |
| `linux.system` | journal | Errors and worse |
| `linux.av` | journal | Everything from Defender for Endpoint and ClamAV units |

Command lines and script text are stored as sensitive fields and need the
`log.view_sensitive` permission to be seen.

## Tuning what is collected, and sources of your own

The agent setting `logs.sources` (a document, on the Agent settings pages at the
platform and an organization) changes the defaults above: a built-in source on or
off, event codes added (`include`) or dropped (`exclude`), a lowest level that
adds events of that level or worse, and up to ten sources of your own, each a
Windows channel, or a systemd unit or syslog identifier on Linux, with its own
codes, level and extra field names that count as sensitive (a custom source can
mark more fields sensitive, never fewer; its rendered message is then left out).
Nothing set keeps the defaults. The server and the agent check the document with
the same rules; the agent hands it to the collector through the spool.

A source can be marked a **priority source** (`priority` in its tuning). Built in,
the priority sources are Security, Defender, Sysmon, `linux.auth`, `linux.audit`
and `linux.av`. A priority source's events are sealed into blocks first, and when
a computer's spool is full the oldest blocks of the other sources are dropped
before any priority block.

`linux.file` reads `/var/log/auth.log` or `/var/log/secure` only on a computer
whose journal keeps nothing (journald stopped, or `Storage=none`): elsewhere the
journal holds the same messages and reading both would store each twice. The
agent opens the files and passes them to the collector, which cannot read them.

## Syslog destinations

Settings, then **Syslog destinations**, is one list of places to send logs to
(a syslog server or SIEM). Each has a name, the transport (TLS, TCP, UDP, RELP,
RELP with TLS; UDP carries the audit log only), the address, an optional CA and
client certificate (the key is stored encrypted), and what it carries: the
**audit log**, **device logs**, or both. For device logs it can be limited to
some organizations and some sources, takes a facility (local0 by default), and
says whether command lines and scripts go (yes by default: a SIEM needs them).
The old audit forwarding setting is the first destination of the list, with its
position.

* The audit log goes in order, as it did, with the hash chain, from a position
  kept for each destination; audit retention waits for every destination that
  carries it.
* Device logs are read from the log store in the order they were stored, up to
  an exact horizon (the oldest store transaction still running), so no block can
  appear behind a position. A destination without a position starts at the
  horizon and says from when. If the store is reset or restored, or went back,
  the position is reset to the horizon and the gap is shown and audited
  (`logs.position_reset`); if the store dropped blocks the destination had not
  received (it was down past retention), the events missed are counted from the
  store's hourly facts, shown, and audited (`logs.gap`).
* Each message is RFC 5424: the host name of the computer, `easyrmm`, the source
  as message ID, and the event as JSON with its organization, site and device
  (ids and names), source, code, level, time, fields and, if allowed, sensitive
  fields. A destination that fails for 15 minutes raises a console alert and the
  audit events `logs.forwarding_failing` and `logs.forwarding_recovered`.
* Destinations belong to super administrators. An organization's administrators
  keep destinations of their own on the organization's **Logs** tab: they carry
  that organization's device logs only, never the audit log. One on a private,
  loopback or unspecified address is stored but not dialled until a super
  administrator approves it (Settings, Syslog destinations, Organizations' own
  destinations); moving it to another address takes the approval away.
  They follow the address policy that notification channels follow: public
  addresses are allowed; private networks, the networks of the server's own
  interfaces and destinations the server routes other than by its default route
  need an approval, which names the addresses it covers (an address, or the
  addresses a name resolves to when it is approved); the server itself, the
  deployment's own names, loopback, link-local, cloud metadata and other
  reserved ranges are never allowed.

## Retention, mode and limits

Settings, then **Log settings**, sets the platform's values. An organization's
own are set on the **Logs** tab of its page, by the same administrators (the
platform's value is inherited until an organization has its own):

* **Keep logs for** 7, 14, 30 (the default), 60, 90, 180 or 365 days, counted
  from receipt. A longer time applies to logs received from then on.
* **Mode**: kept and forwarded, or **forward only**. Forward-only blocks go into a
  class that searches and the console never read; they are kept until forwarded
  and at most seven days, and no hourly counts are kept for them.
* **Most per device a day** (256 MiB compressed by default) and **most per
  organization a day** (none by default): what is sent past a limit is dropped
  and counted.

* **Size cap for the store** (none by default) and each organization's **share
  of the disk**: see the next section.

Log settings also shows what each organization has stored. An organization's
administrators can see how their logs are kept on the organization's Logs tab,
and purge one device's collected logs (`DELETE /api/v1/devices/{id}/logs/purge`,
audited as `logs.purged` with the counts); the device's stream position stays, so
a block the agent still holds is not stored again.

When a device is moved to another organization, its earlier logs stay with the
organization that held it. The move dialog offers *Delete its earlier collected
logs after 7 days*. The request is audited (`logs.purge_requested`) and shows on
the device's Logs tab, where someone who manages the old organization can cancel
it (`logs.purge_canceled`). After seven days only the logs of the old
organization are deleted and the counts are audited as `logs.purged`. If the
device comes back to that organization first, the request ends.

## What the device's Collected logs tab shows of logging

Under *Logging status* the tab shows what the last run of Configure logging did
with each setting (set, already in place, managed elsewhere with the owner, checked
only, does not apply, failed, put back) and, on Linux, whether the authentication
log's file is read: it is read only where the journal keeps nothing, and the tab
says when the journal keeps the messages or there is no file. The agent reports
this when it changes and at least once an hour.

## The disk

The log store stops taking logs before the disk fills. The **Disk** card of
Settings, Log settings shows what the store holds, the free space of the logs
disk, the floor and the cap.

* **The free-disk floor** is 10 GiB or 5% of the disk, whichever is larger. Below
  it ingest stops for everyone: computers keep their spools and pause, a notice
  says so, and it resumes by itself above the floor. Where the disk is shared
  with the server's data directory, the floor also keeps twice the main
  database's size for it and the updater's copy.
* **The size cap** (Settings, Log settings, Platform) stops ingest for everyone
  when the store reaches it. None by default.
* **Each organization's share.** Once the store is past 90% of the usable space
  (the disk less the floor), organizations that hold more than their share are
  refused first, so that one cannot stop the others. The default share is twice
  the organization's part of all computers; an organization's own percentage
  replaces it.
* **The ballast file**, 2 GiB of random data in the logs directory, is written by
  `setup.sh` when there is room above the floor (it never fails a run or an
  upgrade). If the disk fills anyway, delete it to start PostgreSQL again. The
  card warns when it is missing; the next `setup.sh` run tries again. On a
  copy-on-write filesystem with snapshots (btrfs, ZFS) deleting it may free
  nothing.

The server reads the disk through a read-only mount of the logs directory
(`${EASYRMM_LOGS_ROOT}`, by default next to the data root as `<data root>-logs`,
at `EASYRMM_LOGS_ROOT_PATH` in the container). Without the mount the free space
is not measured and the card says so; the size cap and the quotas still apply.

## Logs of what was deleted

* Deleting an organization or a site records it, in the same transaction, and the
  server deletes that scope's logs from the store ten minutes later (so that
  batches in flight have ended). The deletion is audited as `logs.purged` with the
  counts. A device removed on its own leaves its logs until retention ends.
* Logs of an organization the main database does not have (after a restore of
  the main database, say) are **orphaned**. The Organizations table shows them
  to super administrators, and nothing deletes them but their retention and the
  **Delete logs** button, so that a wrong or restored main database never deletes
  logs by itself.

## Detections and rollbacks

The evaluator that turns matches into alerts runs on one server at a time (a
lock held in the log store). It keeps its position in the main database, with the
alerts. If the main database is restored from a backup older than the store (the
updater's rollback), the matches the store handled after the backup are
evaluated again and the alerts they open are marked replayed: they appear, and
no notification is sent again for events received before the rollback. An audit
policy change made by a Group Policy object EasyRMM edited shortly before (within
3 hours, with audit settings in the change) is shown as EasyRMM's own and opens
no alert; the Logs page shows the cause on such events as the computer's tab
does.
