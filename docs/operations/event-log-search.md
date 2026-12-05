# Searching, counting and exporting event logs

On a Windows computer's **Event logs** tab, under **All events**, the filter reads the computer's own logs when you ask. This page covers
what sits beside the filter. Changing and clearing a log is in [Changing and clearing an event log](event-log-management.md).

You need `eventlog.view` at the computer's site. The Security log, command lines and scripts, and every `.evtx` file need
`log.view_sensitive` as well, from an organization-wide role. Reading a result needs `job.view_sensitive` too, and only the person who asked
reads it.

## Presets

**Presets and saved searches** fills the filter for a common question and runs it: unexpected shutdowns, blue screens, disk and storage
errors, Windows Update failures, service crashes, application crashes, authentication failures (Security log), driver errors, hardware errors
(WHEA) and network connectivity problems. A preset is a starting point: change any field after you pick it. A preset can match a little
more than its table, never less: its providers and IDs are alternatives within each list.

### Where each preset's IDs come from

Checked on 2026-12-03 against Microsoft Learn. "Page" means Microsoft documents the ID there. "Not on a Microsoft page" means no Learn page
that defines the ID was found; it is the usual meaning of the ID, kept because it is well known.

| Preset | IDs | Source |
|---|---|---|
| Unexpected shutdowns | Kernel-Power 41, EventLog 6008, User32 1074 | Page: [Troubleshoot unexpected reboots using system event logs](https://learn.microsoft.com/en-us/troubleshoot/windows-server/performance/troubleshoot-unexpected-reboots-system-event-logs) and [Event ID 41](https://learn.microsoft.com/en-us/troubleshoot/windows-client/performance/event-id-41-restart). 6006 (the Event Log service stopped, a clean shutdown) is not on a Microsoft page |
| Blue screens | Kernel-Power 41, WER-SystemErrorReporting 1001 | Page: the same reboot article. volmgr 46 (crash dump initialization failed) is not on a Microsoft page |
| Disk and storage errors | Ntfs 55 and 98, 129, 153, 157 | Page: [Guidance for troubleshooting data corruption and disk errors](https://learn.microsoft.com/en-us/troubleshoot/windows-server/backup-and-storage/troubleshoot-data-corruption-and-disk-errors). 129 and 157 were added from it. disk 7, 11 and 51 and volmgr 46 are not on a Microsoft page |
| Windows Update failures | WindowsUpdateClient 20, 25, 31 | Not on a Microsoft page (the reboot article above documents only 19, install succeeded). The preset now reads the WindowsUpdateClient Operational log too, where 25 and 31 are written |
| Service crashes | Service Control Manager 7000, 7009, 7023, 7024, 7031, 7034 | Not on a Microsoft page (7045, service installed, is on the reboot article and is not in this preset) |
| Application crashes | Application Error 1000, Windows Error Reporting 1001, Application Hang 1002 | Page for 1000 and 1001: [The application or service crashing behavior troubleshooting guidance](https://learn.microsoft.com/en-us/troubleshoot/windows-server/performance/troubleshoot-application-service-crashing-behavior). 1002 is not on a Microsoft page |
| Authentication failures | Security-Auditing 4625, 4771 | Page: [4625](https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/auditing/event-4625), [4771](https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/auditing/event-4771). **4776 was removed**: [its page](https://learn.microsoft.com/en-us/previous-versions/windows/it-pro/windows-10/security/threat-protection/auditing/event-4776) says it records successful validations as well as failed ones (Error Code 0x0 is a success), and a preset cannot tell them apart |
| Driver errors | Service Control Manager 7026, Kernel-PnP 219 | Not on a Microsoft page |
| Hardware errors and WHEA | WHEA-Logger 1, 17, 18, 19, 46, 47 | Not on a Microsoft page |
| Network connectivity problems | DNS Client 1014, NetworkProfile 10001 | Not on a Microsoft page |
| Hyper-V virtual machine problems | Every critical, error and warning event of the VMMS-Admin and Worker-Admin channels (no ID list) | Not an ID preset: channels and levels only. Shown on a Hyper-V host |

Only presets whose every ID has a page are marked confirmed in the console: *Authentication failures*, and *Unexpected shutdowns* apart from
6006, which the earlier check accepted.

## Saved searches

**Save this search** keeps the filters you have set under a name. You keep up to 50, and nobody else sees them. **The text of a search is
never saved**: it is what you hunt for, a user's name, an address, sometimes a password seen in a log, and a saved search lives until you
delete it. Choose a saved search that had text and the page says so; type the text again.

## Counts

**Count these events** counts what the filters select, without reading their messages: the 100 largest groups of provider, event ID and level,
and the number per hour (ranges up to 7 days) or per day (up to 90). It reads at most 1,000,000 events or for 45 seconds, and says how far back
it counted. A count ignores the text box. Choose a group's event ID to see its events.

## Archived logs

When a log is set to *archive when full*, Windows keeps each full log as `Archive-<log>-<time>.evtx` beside the logs. **Show archived logs**
lists them; tick one to search it like any log. An archive of the Security log needs permission to see the Security log, and is not listed
without it. Only files of that name in that folder can be searched.

## Export

- **Shown events, CSV** and **JSON lines** save the events on screen, as your result holds them: nothing you may not see, and recorded as
  `eventlog.export`. **This event, CSV** saves the event you selected. A CSV cell that starts with `=`, `+`, `-`, `@` or a tab gets a `'` in
  front, so a spreadsheet does not run it.
- **Make the file** makes a file of the whole filter on the computer and sends it to the server:
  - **JSON lines**, up to 100,000 events of at most 8 KiB each, compressed. The server reads it line by line with the same rules as a search
    result, hides what you may not see, and only then offers **Download JSON lines** or **Download CSV**. A file that breaks a rule is refused,
    deleted and recorded as `eventlog.refused_on_device`.
  - **.evtx** with its messages, packed as a zip, for opening in Event Viewer elsewhere. An `.evtx` cannot hide command lines and scripts, so it
    needs `log.view_sensitive` and your second factor, and it leaves out the text of the search.

A file is at most 64 MiB packed, and is kept **24 hours**. One file is made at a time on a computer, and you can have three being made. The
computer checks it has free space (the file and 1 GiB more) before it starts. Super Administrators set the space all files may take together
under **Settings, General** (10 GiB by default); at the limit, new exports and clear backups are refused and the page says why. The files are in
the database, so they are part of its [backup](backup-restore.md). When the files reach **80%** of the limit a notice opens for Super
Administrators (*The space for exported event log files is nearly full*), and another at 100%; both close when the files fall below 80%.

## Trends from collected logs

The server also counts, for each computer, how many events of each ID a Windows log produced each day, from the logs the collector sends.
They are kept a year, so a trend reaches back past what the computer's own logs still hold. `GET /api/v1/devices/{id}/collected-logs/trends?since=&until=&id=`
returns them (needs `log.view`); the **Collected** mode of the Event logs tab shows them as *Events per day*.

## Collected logs

For a computer whose logs the collector gathers ([ADR-0060](../architecture/adr/0060-collecting-logs.md)), the tab has two modes. **On the
computer** reads the computer's own logs, as far back as the computer keeps them. **Collected** reads what the server stored, for people with
`log.view`: it holds history after the computer's logs have wrapped and works while the computer is off. A collected Windows event has
**Open on the computer**, which opens the event and the ten minutes either side of it. If the log has moved on, the page says *Not found on the
computer: it was overwritten or cleared since*. Linux computers have the collected mode only.
