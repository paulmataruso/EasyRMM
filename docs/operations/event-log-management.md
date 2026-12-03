# Changing and clearing an event log

On a Windows computer's **Event logs** tab you can change a log's size, what it does when full, whether it is on, and clear it.
Pick one log in the list (one box ticked) and the **Manage** card appears under the list. You need a role that may change logs:

| Log | Permission | Who has it |
|---|---|---|
| Every log but Security | `eventlog.manage` | Site Administrators and up, at their sites |
| Security | `eventlog.clear_security` | Organization Administrators and up, from an organization-wide role only |

Reading the result of a change also needs `job.view_sensitive`, like any other job. Every change asks for your second factor
(step-up), is a job on that one computer, and is recorded in the audit log. Only one change runs on a computer at a time.

## Settings

- **Maximum size**: 1 MiB to 4 GiB. Windows keeps sizes in steps of 64 KiB, so EasyRMM rounds up.
- **When the log is full**: overwrite events as needed, archive the log when full, or do not overwrite events.
- **Log is on**: Application, System and Security cannot be turned off.

The card shows what each choice does before you apply it, and you tick that you have read it. After the change the card shows the
settings **before** and **now**, as the computer reported them, and an **Undo this change** button that puts the old values back.

Some changes are refused, on purpose:

- The Security log is only ever set to overwrite events as needed. A full Security log that cannot overwrite can stop the computer
  (the *shut down if unable to log security audits* policy). The card shows that policy's value as the computer reports it.
- On a computer where that policy is on, no other log is set to *do not overwrite* either.
- A larger size needs free space on the log's disk: the extra size plus 1 GiB.
- Changing the size of the Security log asks you to type the computer's name and the log's name, since a smaller log loses its oldest
  events sooner.

## Clearing a log

**Clear this log…** works on Admin and Operational logs. You type the computer's name and the log's name, tick that you understand,
and confirm your second factor. The computer first saves the log to a file, then empties it:

- The file is `EasyRMM-cleared-<log>-<time>.evtx` in `C:\Windows\System32\winevt\Logs\EasyRMM-backups`, a folder only SYSTEM,
  Administrators and the Event Log service can open. You can open it in Event Viewer (**Open Saved Log**).
- It is kept 30 days, then the agent deletes it. The card shows its name and SHA-256.
- If the disk has less free space than the log's size plus 1 GiB, nothing is cleared.
- If saving or clearing fails, the card says the log was not cleared. If the log was emptied but the file is missing, the card says
  so in red.

Windows records the clear itself (event 104 in the System log, 1102 for the Security log). Clearing the Security log removes the
record of every sign-in and change on the computer, so it needs its own permission.

## Not built yet

Downloading the backup from the console (it stays on the computer: fetch it through the device's files), exporting events, saved
searches and presets, and the change lock beyond one change at a time on a computer.
