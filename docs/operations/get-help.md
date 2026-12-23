# Get help

A person at a Windows computer asks for help from the EasyPatch tray icon, and
you answer from the console. The design is
[ADR-0121](../architecture/adr/0121-get-help.md). Everything here is done in the
web console.

## Turn it on

It is off until you turn it on.

1. Open the organization, **Agent settings**, card **Get help**.
2. Tick **Show the button on this organization's computers** and save.

In the same card:

- **On servers too.** Off by default: the button is on workstations only.
- **Button text.** Up to 30 characters; empty shows **Get help**.
- **Days to keep screenshots.** 1 to 365; 30 by default.

A site can be set to **On**, **Off** or **Same as the organization**, with its
own button text, on the site's **Agent settings** tab.

The window shows the logo and title set under **Settings**, *Quick Assist
splash*.

## Which computers can show it

The card counts them. A computer needs Windows, the EasyRMM agent and the
EasyPatch agent, both from this release or later. Linux and macOS do not have
Get help. The button appears within a heartbeat or two of turning it on, and
stays visible even where the patching policy hides the tray icon.

## What the person does

They click the tray icon, write what is wrong, optionally press **Add a
screenshot** (one picture per screen; only the ticked ones are sent), and press
**Send**. Nothing is captured unless they press that button. They get a request
number and see when someone takes it, and the closing message if you write one.

## Answer a request

**Help requests** in the menu shows open requests, the oldest first. A request
shows the person's words, the computer, the history and your notes.

- **Take** makes it yours. **Close request** ends it, with an optional message
  to the person. **Reopen** brings it back.
- **Note** is for your team; the person never sees it.
- **Show screenshot** loads a picture. Each view is recorded in the audit log.
  **Delete screenshots** removes them at once (backups made earlier still hold
  them).
- **Connect** asks the person to **Allow** or **Not now**. On Allow the remote
  desktop opens. If no answer comes within two minutes, or nobody is at the
  computer, **Connect without asking** appears; using it is recorded.

The question before connecting is a courtesy of this button. The device page's
remote desktop works as before and asks nothing.

## Be told about new requests

On the organization's **Notifications** tab (or in **Settings** for every
organization), add a rule, set **What the rule is about** to **Notices**, set
**Notice** to **List** and tick **Help request from a person**. The message names
the request and the computer and links to **Help requests**. It never carries
what the person wrote.

## Limits

A person can send 3 requests in 10 minutes and 10 a day; a computer 20 a day,
with 5 not closed; an organization 500 not closed. Closed requests are deleted
after a year, and with the device when it is deleted.

## If the button does not appear

- Check the organization's and the site's setting, and, for a server, **On
  servers too**.
- Check the computer is Windows and both agents are up to date (the device page
  shows the EasyPatch agent's state).
- The person has to be signed in; the icon may be under Windows' hidden icons
  arrow.
