# ADR-0121: Get help, a support request from the person at the computer

* Status: Proposed (2026-12-23). Design only; nothing is built.
* Asked for by the owner (2026-12-23). Offered: "A 'Get help' item [on the
  tray icon] would let the user describe the problem and attach a
  screenshot. You'd see the request in the console and start Quick Assist
  from it with one click." Answer: "Yes get help is a smart idea."
  Everything below that goes further is the writer's proposal.
* Builds on: [ADR-0096](0096-both-agents-on-every-device.md) (both agents),
  [ADR-0059](0059-the-agents-websocket-channel.md) (push channel),
  [ADR-0070](0070-defender-exclusions-at-install.md) (the
  locked program folder), [ADR-0053](0053-one-notification-sender.md)
  (notifications), [ADR-0080](0080-quick-assist.md) (Quick Assist and its
  branding), ADR-0007 (audit), `server/internal/devscope`.
* Migration reserved: `00231_get_help.sql`.

## What exists today

* **The tray** is `EasyPatch.Agent.exe tray`, started by the EasyPatch
  service in every signed-in Windows session. It runs as the user, holds no
  credential, and talks to the service over `\\.\pipe\EasyPatchAgent`
  (`TrayPipeServer`, `TrayBroker`, `TrayFrames`). The patching policy can
  hide its icon. Linux and macOS have no tray.
* **The EasyRMM agent** (Go) has the device key, the signed push channel and
  the server relationship. It has no user interface in the user's session.
* **Quick Assist is not for managed computers.** ADR-0080 sessions are a
  downloaded runner that makes a temporary device; on a managed computer
  that would make a second device record. A managed computer is reached with
  the device's own remote desktop (MeshCentral), which today asks the person
  nothing. So "start Quick Assist from the request" is built here as: ask the
  person to Allow, then open the existing remote desktop session.

## Decision

### Who shows it, and how it reaches the server

The **EasyPatch tray shows** Get help; the **EasyRMM agent service carries**
it. One icon, and the request goes straight to EasyRMM, signed with the
device's key. The patching engine never sees it.

* The EasyRMM service serves a second pipe, `\\.\pipe\EasyRMMHelp`. The tray
  connects to both pipes. Over the new one it learns whether Get help is on,
  the label, the branding and the state of this person's requests, and it
  sends a request and its answer to a connect question.
* No inbound port. Server to agent uses the ADR-0059 channel (heartbeat as
  the fallback); agent to server is an ordinary signed HTTPS call.
* Rejected: a second tray icon from the Go agent (two icons, a second
  program in every session); sending through the EasyPatch service and
  engine (two hops, and the engine holds none of EasyRMM's tenancy).

**Pipe rules**, on top of what `TrayPipeServer` already does:

* First instance only; SYSTEM and Administrators full; interactive users
  read and write without the right to create instances; network logons
  denied.
* The service accepts a client only when its session is not 0 and its
  process image is `EasyPatch.Agent.exe` in the installed, administrator-only
  folder.
* The tray sends only when the pipe's server process is in session 0, so a
  user program that takes the name first receives nothing. It connects with
  identification-level impersonation only.
* The service takes the session and the user name from Windows, never from
  the message.
* Fixed message types, length-prefixed, at most 5 MiB for a submit and
  16 KiB for anything else; two connections per session, 64 in all.

A program running as the same user can still imitate that user (by driving
their tray). That gains nothing the person could not do by clicking, and the
limits below bound it. It cannot speak for another user or another computer.

### What the person sees

* A tray menu item and left-click entry with the organization's label
  (default **Get help**). While Get help is on, the icon is shown even if the
  patching policy hides it.
* A small window: the logo and title from the existing Quick Assist branding
  (one brand for the server; there is no per-organization branding today, and
  this ADR adds none), the organization's name, a box "What do you need help
  with?" (required, 2,000 characters, with a count), **Add a screenshot**,
  and **Send** and **Cancel**. A line says who will receive it and how long a
  screenshot is kept.
* After sending: "Your request was received" with a short reference. Then, as
  it happens: "Anna is looking at your request", "Anna wants to connect"
  (below), "Closed", with the closing message if one was written. The tray
  keeps this person's open requests under the same menu item.
* If it cannot be sent, the text stays in the window and it says so, with
  **Try again**. Nothing is queued on disk.
* Accessibility and wording: every control has a label for screen readers, a
  logical tab order, Enter and Esc work, no information by colour alone,
  follows Windows text size, dark mode and high contrast as the existing
  tray windows do; short plain sentences, no product or protocol names.

### Screenshot

* Only when the person presses **Add a screenshot**. The window hides, the
  tray (running as the user) captures, the window returns with a preview.
* Several screens: one picture per screen. The screen the window was on is
  ticked; the others are shown unticked. Each can be enlarged, ticked or
  removed. Only ticked pictures are sent, at most 4.
* JPEG, long side at most 2,560 pixels, at most 1 MiB each and 4 MiB in all.
  A locked screen or a Windows security prompt cannot be captured, and the
  window says so.
* The server decodes and draws each picture again (as `ProcessLogo` does), so
  nothing but pixels is stored, and refuses anything else.
* Stored in PostgreSQL with the request, under row-level security. Deleted
  after **30 days** (organization setting, 1 to 365), or at once by an
  operator with Delete screenshot. Backups taken before then still hold it.

### Connect

* **Connect** on a request needs `device.remote_desktop` on the device, an
  online agent and the requester still signed in. The server sends a signed,
  single-use push naming the request and the technician, valid 2 minutes.
* The tray shows: "Anna (Contoso IT) wants to see and control your screen.
  **Allow** / **Not now**." The answer returns through the agent.
* On Allow the console opens the existing remote desktop session in the tab
  the click already made (so it is one click and no pop-up is blocked).
* On Not now nothing opens. On no answer the console says so and offers
  **Connect without asking**, which is what the device page already allows;
  it is audited as such.
* This Allow is a courtesy on the request's button, not a security boundary:
  the device's own remote desktop button still works without asking, as
  today.
* Where several people are signed in (a terminal server) the request names
  the session's user; the technician picks that session in the viewer.

### Requests

* States: **open**, **in progress**, **closed**. **Take** sets in progress
  and the assignee; **Close** takes an optional message to the person;
  **Reopen** by an operator. A person who still needs help sends a new one.
* **Notes** are internal. Only the closing message reaches the person.
* A request records organization, site, device, Windows user name, time,
  text and pictures. It stays with the organization it was made in if the
  device moves, and is removed when the device is deleted. Closed requests
  are kept one year.

### Who may do what

Existing permissions, checked at the device; no new ones.

| Action | Permission |
|---|---|
| See requests, text, notes | `alert.view` |
| Take, close, reopen, note | `alert.manage` |
| See or delete a screenshot, Connect | `device.remote_desktop` |
| Turn Get help on, set the label | `org.manage`; a site's override `site.manage` |
| Notification rules | as ADR-0053 |

Audited: `help.request.create` (actor: the agent, with the user name),
`.take`, `.close`, `.reopen`, `.note`, `help.screenshot.view`, `.delete`,
`.expire`, `help.connect.ask`, `.allow`, `.refuse`, `.timeout`, `.unasked`,
and `help.settings.update`. The audit log never holds the text or a picture.

### Telling operators

A help request is **not an alert**: an alert is a condition on a device that
is evaluated and resolves itself, and would mark the device unhealthy.

* The console: a **Help requests** navigation entry with a count of open
  requests, also in the page title; the list refreshes every 15 seconds.
* ADR-0053: rules gain a third source, **help requests**, beside alerts and
  notices, filtered by organization, site and group, using the same channels
  and sender. It sends on open and reopen, without the alert wait, digest
  delay, maintenance windows or fleet silence. The message has the device,
  site, user name and a link, not the text or a picture. `devscope` is
  checked as for any automatic send.

### On, off and label

One row per organization (`enabled`, `label`, `screenshot_days`,
`include_servers`) and an optional site row (inherit, on, off; label).
**Off by default**, because a queue nobody watches is worse than no button.
Workstations only unless servers are included. The label is at most 30
characters, cleaned as `CleanBrandText` does. The setting reaches the agent
in the heartbeat answer and by the settings push.

### Abuse limits

Enforced by the server, and first by the agent: per user on a device 3 in
10 minutes and 10 a day; per device 20 a day and 5 not closed; per
organization 500 not closed. Text at most 2,000 characters, no control or
format characters except line breaks; shown as plain text everywhere. A
resend of the same request ID is accepted once. A refusal tells the person
plainly and when to try again.

### Console page

In the existing design system; the UI design pass comes later.

* **List**: state, first line of the text, device, user, organization, site,
  assignee, age, a mark when a screenshot exists. Open first, oldest first.
* **Filters**: state (open and in progress by default), organization, site,
  assigned to me, device; text search.
* **Detail** (side panel): full text, pictures (loaded only on request, since
  each view is audited), device facts and a link to the device, history and
  notes. Actions: Connect, Take, Close, Reopen, Add note, Delete screenshot.
* The device page shows its open requests. Settings are on the organization
  and site pages.

### Other platforms and missing parts

Windows only. A device shows Get help as **unsupported** (Linux, macOS),
**unavailable** (no linked EasyPatch agent, or an EasyRMM or EasyPatch agent
too old) or **on**, and the settings page counts them. Linux desktops come
later (a `.desktop` entry opening the same form); macOS after that.

## Testing

* **Go**: pipe framing and fuzzing, limits, refusals; on a **Windows CI
  runner**, the pipe's ACL, refusal of another program and of a second
  local user's squatted name.
* **.NET**: tray window logic, monitor choice, sizing caps, the server-check
  on connect, behind a capture interface.
* **Server integration**: tenant and site isolation and row-level security,
  each permission, rate limits, picture re-encoding, retention, notification
  rules, connect expiry and single use, audit rows.
* **Web**: list, filters, detail, Connect states.
* **Owed on real machines**: a Windows 11 test VM with a person signed in
  (menu, window at 100 and 150 percent scale, two screens, send, connect,
  Allow, Not now, no answer, close), and a second signed-in user. A CI
  runner cannot prove screen capture or the tray.

## Phases

1. Request and screenshot, console list and detail, settings, audit, limits,
   retention, count badge and notification rules.
2. Connect with Allow.
3. Later: a Start menu shortcut (Windows 11 hides tray icons in the
   overflow), Linux, then macOS.

## Questions for the owner

1. Should **Connect** on a request ask the person to Allow first?
   *Recommended: yes, with "Connect without asking" offered after no answer.*
2. Should Get help be **on or off** for existing organizations?
   *Recommended: off until turned on per organization.*
3. Show it on **servers** too? *Recommended: no, workstations only, with a
   switch.*
4. Should notifications (email, Slack, Teams) **include the person's text**?
   *Recommended: no, a link only; people type passwords into such boxes.*
5. How long are **screenshots** kept? *Recommended: 30 days.*
