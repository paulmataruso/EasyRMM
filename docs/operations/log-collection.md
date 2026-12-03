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

Owners win. A value that Group Policy (or any policy) holds is never written:
the console log shows it as *managed elsewhere*. Where the agent cannot tell
whether a domain's policy owns audit policy (a computer joined to a domain), the
audit table is *check only*: compared, never written. Group Policy's resultant
set is not read yet, so on domain members audit policy is not set by Configure
logging; set it with a Group Policy, or turn on collection only.

## Undo

Turning `logs.configure` off, or `easyrmm-agent uninstall`, puts back every
recorded value that still has what was set. The persistent journal stays,
since removing it would delete the logs kept since: remove it with
`rm -r /var/log/journal` and `systemctl restart systemd-journald`. auditd is
removed only if EasyRMM installed it, no other EasyRMM rules file remains, the
package's own files are unchanged and removing it removes nothing else.

## Where to see what it did

The agent writes each change, and each setting it left and why, to the
device's agent log (device page, Logs).
