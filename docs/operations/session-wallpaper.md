# Session wallpaper

While a technician has a remote desktop session open on a Windows computer (a MeshAgent or Direct desktop, or the Remote Desktop app), its desktop shows the computer's details; when
the last session ends, the user's own wallpaper comes back exactly as it was. Nothing is installed: the agent draws the
picture itself (ADR-0111). What it says and looks like is designed in the console (ADR-0142).

## What the technician and the user see

* With the built-in design, the desktop shows a dark picture with a panel at the top right: host name, IP addresses,
  operating system, uptime, organization, site and the technician who opened the session ("and others" when several are
  connected). With your own design, it shows that.
* The picture appears within a second or two of the session opening and goes about 10 seconds after the last one closes.
* The user's wallpaper, picture style, background colour and slideshow settings are put back exactly. A user who chooses
  another wallpaper during a session keeps their choice.

## Setting it up

It is on for every organization. To turn it off for one: **Settings**, **Session wallpaper**, clear **Show on remote
sessions** in the organization's row (the same switch is in the organization's **Edit** dialog). It needs the settings
permission, is recorded in the audit log and applies to devices the next time they check in. An organization's own
administrator without that permission sees, in the **Edit** dialog, only the name of their organization's design and
whether it is shown.

## Designing it

**Settings**, **Session wallpaper**. Everything here needs the settings permission. The **Remote access** tab of an
organization or a site says which design its computers show.

1. **New design** (or **Duplicate**) makes a copy to work on. The built-in **EasyRMM default** cannot be changed.
2. In the editor: **Background** sets a color, a wallpaper picture (fill, fit, stretch, center or tile) and an overlay
   that darkens or lightens it behind the text. **Add picture** places a logo; drag it, resize it by its handle.
   **Add text** places a text box; **Insert a field** puts in the computer's facts. A line whose fields are empty on a
   computer is left out. Choose **Second column (tab)** to line values up after labels.
3. Check the other screen shapes, use **Preview on a device** to see it with a real computer's facts, and **Save**.
4. Back on the list, choose it for an organization, or as the design of every organization without one of its own.

Arrow keys move the selected layer (Shift for bigger steps), Delete removes it, Ctrl+Z and Ctrl+Y undo and redo.
Pictures are PNG or JPEG, up to 8 MB and 8000 by 8000 pixels. Computers draw a saved design from their next check-in;
agents older than this feature keep the built-in picture.

## How it works, in short

* The remote gateway counts each device's open desktop relays. The heartbeat answer carries the count and the names while
  it is above zero and the organization allows it. The server also nudges the agent over its channel when the count
  changes.
* The agent saves the user's wallpaper settings in `bginfo-state.json` (the agent's state folder) before it changes
  anything, draws a BMP in the `bginfo` folder there, and sets it in the viewed session through a short helper
  process (`easyrmm-agent wallpaper-helper`) that runs as that user. It never asks Windows to write the change to the
  user's profile, and it restores in a way that is correct whether or not Windows wrote it anyway.
* For an organization with its own design, the agent reads it and its pictures from the server, checks their SHA-256
  and keeps them in `bginfo\designs`. If that fails it draws the built-in picture, tries again every minute, and logs
  `session wallpaper: the design could not be read`.
* Only a session a technician is viewing through EasyRMM is drawn on: the console while a MeshAgent or Direct remote desktop is
  open, and a Remote Desktop app session that EasyRMM brokered (it is recognised by its client address, which is the computer
  itself because the agent's relay connects locally). Other users' sessions, including their own RDP sessions, are never
  touched. Each is put back when its viewing ends or its user signs out.

## When something is wrong

* **The picture stays after a session.** Restart the agent service: it reads the state file, asks the server whether a
  session is open and restores. The agent log has `session wallpaper restored`. If nobody is signed in, the entry waits
  for that user's next sign-in.
* **The picture never appears.** The agent log (Windows, `session wallpaper` lines) names the failure. The organization's
  switch may be off; the device needs an agent of this version; a machine with nobody signed in is skipped.
* **Remove it for good.** Turn the organization's switch off; uninstalling the agent restores the wallpaper first.

## Limits

Primary screen only (the picture is drawn at its size). Windows only. One design per organization. **Preview on a
device** does not know the signed-in user or the domain; the computer fills those in itself.
