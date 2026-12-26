# Hyper-V one-click access and saved accounts

How a console and a remote desktop session sign in without questions (ADR-0108). It builds on
[Reaching a virtual machine](hyperv-access.md) and [Saved RDP credentials](remote-access.md).

## One click

In a VM's menu, **Console** and **Remote desktop** open a window of their own at once. There is no dialog first. The window
opens the session itself. Where there are saved accounts to choose between, it asks which one first (see
[Choosing the account](#choosing-the-account)); otherwise the server chooses the account:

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

## Choosing the account

Whenever a remote desktop session starts in the browser (a Windows computer's own, in this tab or a window of its own, or a
virtual machine's) and a saved account applies, one small form asks first:

* **Account** lists every saved account that applies, with its label, `domain\user` and where it comes from (this
  computer, a group, a site or the organization; only you or shared). The default is already chosen. For a computer's own
  credential, which has no default, the one you last connected with on that computer is chosen (this browser remembers its
  id, nothing else).
* **Type an account** connects without a saved one: the computer's session asks for the user name and password; a virtual
  machine's window shows its own fields, with **Save this account for next time**.

**Connect** with a saved account asks for your passkey or authenticator code unless you confirmed it in the last 5
minutes. With no saved account there is no question. A Hyper-V **console** stays one click unless more than one host
account applies. **Reconnect** asks again. The **Remote Desktop app** takes no saved account: Windows asks.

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
level your own accounts come before the shared ones. A group, a site and an organization keep **several** accounts of each
purpose, told apart by label; one of yours and one of the shared ones is the **default**, listed first. The first account
you save is the default until you choose **Set as default** on another; deleting the default passes it to the oldest one
left. A computer keeps one credential of yours and one shared. A shared account needs the organization's switch
(Organization > Remote access, **Allow one shared credential per computer**, off by default) and the right to manage shared
credentials; it is used without being seen, and each use is audited with its level.

Where to manage them:

* the **Credentials** tab of an organization or a site: **Remote desktop accounts** and **Hyper-V host accounts**;
* the **Remote access** tab of a device group (a group has no Credentials tab);
* the host's **Hyper-V tab > Credentials**: what a console and a remote desktop would use now, with where it comes from, and
  the accounts of each level.

**Edit** leaves the password empty to keep the saved one. Every change asks for a second factor. A shared account nobody has
used for 180 days is flagged, never deleted.

## What is audited

Every save, replacement, change of default and deletion, every use and every refusal of an account (`rdp_credential.*`, with the level and the
purpose in the details), and every console and remote desktop session as before. No audit row, log or answer holds a password.
