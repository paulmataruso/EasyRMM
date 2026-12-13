# Session wallpaper

While a technician has a remote desktop session open on a Windows computer (a MeshAgent or Direct desktop, or the Remote Desktop app), its desktop shows the computer's details; when
the last session ends, the user's own wallpaper comes back exactly as it was. Nothing is installed: the agent draws the
picture itself (ADR-0111).

## What the technician and the user see

* The desktop shows a dark picture with a panel at the top right: host name, IP addresses, operating system, uptime,
  organization, site and the technician who opened the session ("and others" when several are connected).
* The picture appears within a second or two of the session opening and goes about 10 seconds after the last one closes.
* The user's wallpaper, picture style, background colour and slideshow settings are put back exactly. A user who chooses
  another wallpaper during a session keeps their choice.

## Setting it up

It is on for every organization. To turn it off for one: **Organizations**, open the organization, **Edit**, clear
**Show device details on the desktop during remote sessions**, **Save changes**. It needs the organization-manage
permission and is recorded in the audit log (`organization.update`, `sessionWallpaper`). It applies to devices the next time
they check in.

## How it works, in short

* The remote gateway counts each device's open desktop relays. The heartbeat answer carries the count and the names while
  it is above zero and the organization allows it. The server also nudges the agent over its channel when the count
  changes.
* The agent saves the user's wallpaper settings in `bginfo-state.json` (the agent's state folder) before it changes
  anything, draws a BMP in the `bginfo` folder there, and sets it in the viewed session through a short helper
  process (`easyrmm-agent wallpaper-helper`) that runs as that user. It never asks Windows to write the change to the
  user's profile, and it restores in a way that is correct whether or not Windows wrote it anyway.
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

Primary screen only (the picture is drawn at its size). Windows only. The fields are fixed.
