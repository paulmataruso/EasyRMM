# Quick Assist

Quick Assist is one-off remote support for a computer that is not enrolled. The
design is [ADR-0080](../architecture/adr/0080-quick-assist.md). Everything here is
done in the web console.

## Give a user a link

On the **Quick Assist** page, click **New link**. Copy the address and send it. The
link works once and ends after 24 hours (change this in **Settings, General**).

The user opens the page and sees three ways in:

- **Download** (Windows or Linux). The program carries its ticket.
- **Link code.** If the program says it has no ticket, or you gave it to the user
  another way, the page shows a code like `7K4-MQ9-2XR` and the server address. The
  user types both into the program. The program shows its consent text first;
  the code is used only after the user says yes. It works exactly once, like the
  download, and a permanent link counts it against its limit.
- **Linux terminal.** The page shows one line,
  `curl -fsSL <server>/qa/<token>/run.sh | sh`. It downloads the program to a
  private temporary folder, runs it, and deletes it when the session ends. Run it
  yourself in a terminal you are looking at: the program asks for permission
  there.

The program shows a six-digit session code. The user reads it to you. You type it
into **Accept**; the console never shows it.

## During a session

- Accept the request, stay on **Active**, and click **Connect** when it appears
  on the row (a few seconds). It opens the remote desktop.
- A Quick Assist session cannot click Windows UAC prompts or the lock screen.
  Ask the user to click them.
- A session ends after 30 minutes with no activity, and after 8 hours. Five minutes
  before, the user is told. Click **Extend** (it appears near the end) to add time,
  once.
- **End session** ends it at once.

## What the user sees

On Windows the program opens one window, not a console. It shows your branding, then asks the
user to **Allow** or **Cancel**, shows the session code, says it is waiting for the technician,
and while the session runs it shows **End session**. If something goes wrong the window says so.
When the session ends the window says what was removed and closes. What the program did is
written to `quick-assist.log` in `C:\ProgramData\EasyRMM\QuickAssist` (or the user's local
data when the program was not run as administrator), for support.

If your server serves a signed Windows agent in place of the release's, that file is the
program and it opens a console too: the window program is the release's, unsigned.

## If a session is slow to start

Open **Details** on the session. It lists each step from the user's **Allow** to
**Connect**, with the time after the accept. A large gap shows where the wait
is: the download (`began` and `checked`, on the user's internet connection),
the program's start on their computer (antivirus), or "online for remote
control" (their computer reaching the remote access address).

## Branding the window

**Settings, General, Quick Assist splash** (you need the settings permission). One brand for the
whole server, whatever the organization:

- **Title or company name**: up to 60 characters. Empty shows "EasyRMM remote support".
- **Message**: up to 300 characters, shown under the title. Empty shows the default.
- **Logo**: a PNG or JPEG up to 2 MB and 4096 by 4096 pixels. The server keeps only the
  picture, scaled to fit 256 pixels. **Remove logo** brings the default back.
- The preview shows the window as the user will see it. **Reset to default** clears all three.

The program shows the default at once and your brand a moment after the user clicks Allow,
because the program says nothing to the server before then. Every change is in the audit log with
the old and new text and the logo's hash.

## Limits you can change

**Settings, General** holds the idle limit, the session length, how long ended
sessions are kept, the download burst and refill for permanent links, the waiting
list size and the number of permanent links per organization. Each has a range
the page tells you.

## Permanent links

A permanent link not used for 90 days is marked **Stale**; after 180 days it is
revoked and the audit log says so. Using it clears the mark.
