# Hyper-V one-click access and saved accounts

How a console and a remote desktop session sign in without questions (ADR-0108). It builds on
[Reaching a virtual machine](hyperv-access.md) and [Saved RDP credentials](remote-access.md).

## One click

In a VM's menu, **Console** and **Remote desktop** open a window of their own at once. There is no dialog first. The window
opens the session itself and the server chooses the account:

1. the **saved account** that applies (see below), else
2. for a console, a **temporary account** the host's agent makes for this one session and removes after, else
3. the window shows **one prompt**: a user name, a password and an optional domain. Tick **Save this account for next
   time** to keep it for the computer it belongs to (the host for a console, the linked computer for a guest); the password
   is sent once and never shown again.

If the host cannot make a temporary account (a domain controller, a policy that stops it, an agent that is too old) the
window asks for an account and says why in one sentence; the browser remembers that for a day so the next console skips the
failed try. If the host does not take the account typed, the window asks again.

A guest session uses the first address the host can prove for the VM, the VM's own suggestion first, and port 3389. Nothing
about the address or the port is asked.

The second line of each, **Console in the Remote Desktop app** and **Remote desktop in the Remote Desktop app**, downloads
the `.rdp` file that connects through the gateway ([Remote Desktop app](remote-desktop-app.md)). Remote desktop is for
Windows computers only: a VM linked to a computer that is not Windows has none.

Every remote access button (Mesh Remote Desktop, Terminal, Files on a device, Quick connect) opens its window with one click.
The arrow beside it opens the same session **in this tab**.

## Saved accounts and where they are kept

An account is kept at one **level**, for one **purpose**:

| Level | Applies to |
|---|---|
| This computer | the host itself (its own credentials marked for consoles) |
| Group | every computer in the device group |
| Site | every computer of the site |
| Organization | every computer of the organization |

| Purpose | Signs in to |
|---|---|
| Host account | the Hyper-V host, for a VM's console |
| Guest account | a virtual machine or other Windows computer, for remote desktop |

For a computer the order is **this computer, its group, its site, its organization**, and the lowest level wins. At each
level your own account comes before the shared one. A shared account needs the organization's switch (Organization >
Remote access, **Allow one shared credential per computer**, off by default) and the right to manage shared credentials; it
is used without being seen, and each use is audited with its level.

Where to manage them: the host's **Hyper-V tab > Credentials** (what a console and a remote desktop would use now, with
where it comes from, and the editor of each level) and the **Remote access** tab of an organization, a site or a group.
Saving and deleting ask for a second factor. A shared account nobody has used for 180 days is flagged, never deleted. The
same one-click rule applies to a Windows computer's own remote desktop: the account that applies is used at once; when none
does, the session's own sign-in form is the only prompt.

## What is audited

Every save, replacement and deletion, every use and every refusal of an account (`rdp_credential.*`, with the level and the
purpose in the details), and every console and remote desktop session as before. No audit row, log or answer holds a password.
