# ADR-0108: One-click Hyper-V access, and saved accounts at every level

* Status: Accepted and built on `feat/hyperv-simple` (builder A of the 2026-12-10 owner batch). Number taken on the branch
  because 0107 is the gateway ADR in its base; the integrator renumbers if another branch took 0108.
* Asked for by the owner (2026-12-10, items 1 and 2): simplify Hyper-V credentials, a Credentials tab, saved accounts at the
  site, organization, group and device levels with inheritance, one-click console and guest remote desktop, no dialogs,
  Windows-only RDP, and "Open in New Window" as the default of every remote access button.
* Builds on: ADR-0079 (saved RDP credentials), ADR-0104 (reaching a Hyper-V VM; the temporary account of A8), ADR-0107 (the
  Remote Desktop app gateway).

## Decisions

* **D1 Saved accounts above a device live in one table, `saved_accounts`.** A device keeps its own credentials in
  `device_rdp_credentials` as before (its sealed password is bound to the device in its associated data, and many readers
  depend on that). The levels above it, group, site and organization, are rows of `saved_accounts`: a purpose (`host` signs in
  to a Hyper-V host for a console; `guest` signs in to a VM or Windows computer for remote desktop), a scope (the person's
  own, or shared with everyone who may use accounts there), and a password sealed with the same secrets key, bound to the
  row, the level, its target, the purpose, the scope and the person. This departs from "extend one table" in the research:
  one table would have made `device_id` nullable and changed the associated data of every existing credential.
* **D2 `Resolve` is the one rule.** For a computer and a purpose the order is: the device's own (the person's, then the
  shared one), its group's, its site's, its organization's; at each level the person's own account first. The lowest level
  wins. A host account of the device level counts only if it is marked for VM consoles. `GET /devices/{id}/saved-accounts/resolve`
  shows the order and reads no secret.
* **D3 Using an account is the same check everywhere.** `OpenForSession` and `OpenForHyperv` open a device credential, and when
  the id is not one they open a `saved_accounts` row after checking its level contains the computer (the site's, the
  group's), its purpose matches the session (console: host; guest or device remote desktop: guest), the organization's shared
  switch for a shared account, the person, the dev scope and a step-up within the window. Every use and every refusal is
  audited with the level and purpose; no password is in an audit row, a log or any answer.
* **D4 One click.** Console and Remote desktop open the session's window at once. The window opens the session itself
  (`credential: {auto: true}`): the server chooses the saved account that resolves for the host (a console) or the linked
  guest, else a console's temporary account (A8, kept as the fallback), else it answers `credential_needed`. Only then does
  the window show one prompt: user name, password and, if wanted, a domain, with a tick to keep the account for the computer.
  The address of a guest session is the host's own first address, the port is 3389 and no confirm word is asked.
* **D5 Windows only.** The server refuses a Remote Desktop session for a device that is not Windows
  (`remote.StartSession`); the web offers none for a Linux device or a VM linked to a Linux computer.
* **D6 The window is the default.** Every remote access button opens a window of its own with one click; the arrow beside it
  holds "Open in this tab" and, for a Windows computer whose agent can relay it, "Open in Remote Desktop app" (the `.rdp`
  through the gateway of ADR-0107, saved as the UTF-16 bytes the server made). The side-by-side choice dialog is gone.
* **D7 The gateway stays**, as the secondary way, for Windows targets only.
* **D8 No host-visibility notes.** The notes on the organization's Virtual machines tab that say which machines are shown are
  removed.

## Rejected

* A second credential table for Hyper-V only, and keystore-based machine credentials (reveal-oriented, no resolve chain).
* A host-side forwarder so VMs on an isolated switch could enroll (permanent infrastructure): the install's refusal says the
  VM's network has no way out to EasyRMM instead (builder B's package).

## Consequences

* Migration `99800_saved_accounts.sql` (the integrator renumbers). Key rotation moves `saved_accounts` passwords too.
* The credentials of a guest are still the linked computer's own; an unlinked VM can be signed in to by a typed account,
  by an account of its group's, site's or organization's `guest` kind.
* The relay contract has one new refusal, `credential_needed`.
