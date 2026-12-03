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

The IDs of *Unexpected shutdowns* and *Blue screens* come from Microsoft's page on event 41. The others are the usual ones for the
question, and have not yet been checked one by one against Microsoft's pages.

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
the database, so they are part of its [backup](backup-restore.md).

## Collected logs

For a computer whose logs the collector gathers ([ADR-0060](../architecture/adr/0060-collecting-logs.md)), the tab has two modes. **On the
computer** reads the computer's own logs, as far back as the computer keeps them. **Collected** reads what the server stored, for people with
`log.view`: it holds history after the computer's logs have wrapped and works while the computer is off. A collected Windows event has
**Open on the computer**, which opens the event and the ten minutes either side of it. If the log has moved on, the page says *Not found on the
computer: it was overwritten or cleared since*. Linux computers have the collected mode only.
