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

- A Quick Assist session cannot click Windows UAC prompts or the lock screen.
  Ask the user to click them.
- A session ends after 30 minutes with no activity, and after 8 hours. Five minutes
  before, the user is told. Click **Extend** (it appears near the end) to add time,
  once.
- **End session** ends it at once.

## Limits you can change

**Settings, General** holds the idle limit, the session length, how long ended
sessions are kept, the download burst and refill for permanent links, the waiting
list size and the number of permanent links per organization. Each has a range
the page tells you.

## Permanent links

A permanent link not used for 90 days is marked **Stale**; after 180 days it is
revoked and the audit log says so. Using it clears the mark.
