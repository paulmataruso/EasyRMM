# Hyper-V access: the console, RDP through the host and the agent install

This page is for the people who use a Hyper-V host's virtual machines from the console
([ADR-0104](../architecture/adr/0104-reaching-a-hyper-v-virtual-machine.md)). It belongs to the page
[Hyper-V](hyper-v.md). It is written area by area, as each is built. **An area that says "Not yet written" is not built
yet**: nothing on this page is available in a release until its area is written.

One thing to know before anything else: **installing the EasyRMM agent in a virtual machine needs a network path from
the virtual machine to the EasyRMM server.** There is no offline mode.

## Who may do what

| What | You need |
|---|---|
| Open a VM's console, or download its `.rdp` file | `hyperv.console` (Site Administrator and up; a Technician does not have it), `device.remote_desktop` at the host's site and, when the VM is a device, on that device. A sign-in check (step-up) each time. |
| Open remote desktop to a VM through the host | `device.remote_desktop` at the host's site and, when the VM is a device, on that device; `hyperv.view`. A sign-in check each time. |
| See or end sessions | See: `hyperv.view`. End: the person who opened it, or `hyperv.manage`. |
| Install the EasyRMM agent in a VM | `hyperv.manage` on the host and `enrollment.manage` at the site you choose. A sign-in check, and the VM's name typed. |

If you may not see a host, a virtual machine or the device it is linked to, the console shows "not found", the same as if
it did not exist.

## The console

Choose **Console** on a running virtual machine. The VM's screen opens in a window of its own, at its sign-in screen or its
desktop, with no dialog first (see [One-click access and saved accounts](hyperv-credentials.md)). If an account is saved for the host
(at the host, its group, its site or its organization) the console signs in with it; if not, it uses a temporary account:
you type no account.

How the temporary account works: the host's agent makes one on the host for this one session, with console access to this one virtual
machine and nothing else, and removes it when the console closes. The account is named `EasyRMM-C-` and eight letters or
digits. Its password is made by the host, is never shown to you, and is kept in memory only for the few seconds it takes to
connect. The audit log records the account's name, never the password: the session's open and close rows name the account
made for it, and the agent's own log has one line for its removal. The "Account created" detection ignores these accounts.

If the console cannot do this on a host, the window says why in one sentence and asks for one user name and password of the
host's Hyper-V Administrators group. That happens on a domain controller (it has no local accounts), when the host's security
policy stops local accounts signing in over the network, when the host's Hyper-V tools lack the access cmdlets, and with an
agent that is too old. If a host once said it could not, the browser remembers that for a day and the window asks at once;
after a day the next console tries again.

If the agent stops while a console is open, the account is removed when the agent starts again, and in any case it stops working
when the session's longest time has passed.

### How long a session stays up

A session has no time limit of its own except the idle time and the longest session of the settings. Behind the scenes the
server pings the host's agent when the session starts and then every 10 seconds, and the agent ends the relay only after 45
seconds with no ping (more than four missed pings). The server also sends the remote desktop service (guacd) a keep-alive
every 5 seconds, so a screen that nobody touches stays connected. Signing out, or ending the sign-in of the person who opened
a session, ends it within 5 seconds.

### Enhanced and basic console sessions

The header of the console window says which session it is.

* **Enhanced session:** the console has the size of the window when it opened, and you sign in inside the virtual machine.
  It needs the host's **Enhanced session** setting on (the host's Overview, "Turn on": type the computer's name; it is off
  until someone turns it on, and the change is audited) and a virtual machine that supports it (Windows 8.1 or Server 2012 R2
  or later, with Remote Desktop turned on). Resizing the window afterwards scales the display; open the console again for a new size.
* **Basic session:** the virtual machine's own display, at the size its video has (1024 by 768 for a new Generation 2 machine),
  shown at the best fit and centred. A console that asked for the enhanced session and could not start it opens the basic one by itself.

## Remote desktop through the host

Choose **Remote desktop** on a running virtual machine. It opens in a window of its own, at once, to the first address the host
itself sees on the virtual machine's switch (the VM's own suggestion first) on port 3389. The saved guest account that applies
is used (the linked computer's own, or one of its group, site or organization); when none does, the window asks for a user
name and password, which you can keep for the linked computer. Remote desktop is for Windows computers: a VM linked to a
computer that is not Windows has none. A VM that is not an EasyRMM computer can be reached the same way.

**Remote desktop in the Remote Desktop app**, the second line, needs no account here: the app asks for the virtual machine's
Windows sign-in. The dialog shows the name to confirm, the time to use the file and the end time.

## Opening in the Remote Desktop app

Each of the two has a second line, **Console in the Remote Desktop app** and **Remote desktop in the Remote Desktop app**: the file connects through the EasyRMM server and the
host's agent, so it works from anywhere (see `remote-desktop-app.md`).

* **Console:** the account is in the file. The dialog shows the one-time password once (Show, Copy; not stored in the browser;
  the clipboard is emptied 60 seconds after Copy when the browser allows the check). Close the dialog and it is gone. If the
  host cannot make the temporary account the dialog says why and the file asks for an account of the Hyper-V host.
* **Remote desktop:** the app asks for the guest's Windows sign-in.

The old direct `.rdp` file with the host's address and the port 2179 panel are removed.

## Installing the EasyRMM agent in a virtual machine

Right-click a virtual machine and choose **Install EasyRMM agent**. It is one line for Windows and Linux machines, and one
action: the dialog opens and goes. The line is shown but off, with the reason, when the machine is not running or is already
linked to a device.

**Needs a network path from the virtual machine to the EasyRMM server.** There is no offline mode. An agent in a machine
calls the server for its whole life, so a machine on a private switch with no way out cannot be managed, however it is
installed. See [the plain failure](#when-it-stops) below.

**What the action does, with nothing typed.**

1. It reads what Hyper-V knows about the machine and takes the system (Windows or Linux) from that.
2. It takes **the account** from the saved accounts: the first guest account of the host's group, site or organization
   (saved at the organization, the site or the group, for guests; the host's own saved sign-ins are not used for
   its machines). The password is opened for this one use, in your session, after your second factor, and the use is
   audited as for any session. The installed computer joins **the host's own site**.
3. It checks the server's addresses, in order, **from inside the machine**, and installs from **the first one that tests
   green**. The check also looks up and reaches the other addresses the installed agents will use (the patching engine's and
   MeshCentral's). It changes nothing in the machine and makes no token.
4. It starts the installer and shows the install's own step list until the new device has enrolled. The device is linked to
   the machine. The link says "needs a check" until the device's serial number or network address matches the machine's.

**What it asks, only when nothing saved answers it.**

* **An account**, once, when no saved account applies: a user and password (Linux: or a private key, and a sudo password).
  It is used for this install and not kept. Save an account once at the organization, the site or the group and it is never
  asked again.
* **The system**, when the machine does not say which it is.
* **Linux only: the SSH key to trust, the first time.** The host reads the machine's SSH key without sending a password
  and shows its fingerprint. Compare it with the machine's console (`ssh-keygen -lf`) and tick **I checked this
  fingerprint**. Nothing is sent until you do; a different key stops the install with `host_key_changed`. If the host
  could prove no address of the machine, it asks for the address too.

There is no typed confirmation: the line already names the machine, and the second factor stays.

<a id="when-it-stops"></a>
**When it stops.** The dialog says which step failed, which server address was tried, and the one fix. For a machine whose
network has no way out: *"This virtual machine's network has no way out to the EasyRMM server. Connect it to a network that
routes to the server, then try again."* Nothing was written in the machine and no token was made. **Every failed check is
written to the audit log** as `hyperv.agent_install_check_failed`, with the step, the code, the address, the machine and the
host, whether or not an install ever started.

Closing the dialog does not stop the install. **Cancel** ends it before the agent enrolls. **Clean up** (you type the
account again) removes what a failed install left, by its install number, and never a working agent.

**What it needs.**

* **Windows:** Windows 10 or Server 2016 or newer, **running** and past its first sign-in set-up. You type an account of
  the machine with a password (not a Microsoft account). The host reaches it through PowerShell Direct.
* **Linux:** a machine with systemd, an SSH server, and `curl` (or `wget`), **running**. The host reaches it over SSH at an
  address it can prove belongs to that machine on a switch the host is on (a machine on a private switch with no host
  network cannot be reached), on port 22.
* `hyperv.manage` on the host and `enrollment.manage` at the host's site.
* A machine that is **not** already linked to an enrolled device.
* For a Linux machine there is no progress inside the machine: the install is judged by the device enrolling within ten
  minutes.

**What it never does.**

* It never keeps the account's password, key, passphrase or sudo password, and never keeps the install token. The token works once, for one hour, and is
  revoked when the install ends in any way.
* It never writes a password or token into a command line, a log, the audit trail or the machine's disk after the install.
* It never touches a machine that has another operation open, and while an install is open it refuses to stop, restart,
  save, reset or delete that machine (`agent_install_running`).
* It never installs by itself: each install is one click and one second factor.

**What the check says about what is there.**

* `already_installed`: an EasyRMM agent is installed, running and enrolled. Install stays off.
* `partially_installed`: part of the agents is there (the patching agent alone, an EasyRMM service that is not running, or an
  identity with no service), for example after a device was removed in an older version. The check is green, says so, and
  **Install** puts the rest in. A folder alone is not an agent.
* Removing a device now removes the EasyRMM agent, MeshAgent **and** the patching (EasyPatch) agent.

**Names the agents use.** The agents the install puts in talk to more than the server address you pick: the patching agent
downloads and enrolls at the patching engine's public address, and MeshCentral has its own. The check tries each from inside
the machine, and nothing is minted or written if one fails:

* `guest_no_dns`: the machine cannot look up the name. The answer names it (`Address:`), for example the public name of the
  server. Give the machine a DNS server that knows it.
* `guest_no_route`: the machine looked the name up but cannot connect to it.
* `guest_tls_refused` or `guest_proxy_required`: it connected but could not make an HTTPS request.

The step says which: `checking other dns`, `checking other route` or `checking other tls` for these other addresses.

When the installer stops with an error the dialog shows `install_failed`: use **Clean up**, then try again.

## Settings

Not yet written. (Idle time, the longest session, the address range of the relay, and whether guest remote desktop may use
the clipboard.)

## What it does not do

Not yet written. (It will list, among others: no session recording; no drive, printing or audio in a console; guests that
cannot be reached.)

## When something is refused

Not yet written. (Each refusal code the console can show, with what to do.) For the install, two codes: `install_failed`
(the installer in the machine stopped with an error: use Clean up, then try again) and `agent_install_running` (an install is
open in that machine: cancel it or wait for it to end). A second **Install** during an install says `already_running`: follow the
one that is open. For guest remote desktop, `console_info_needed` means the server has no fresh facts about the host's addresses
to check the address against: the dialog reads them again and tries once more, so you see it only when the host does not answer. For Linux also `sudo_password_wrong`, `no_sudo`, `ssh_key_invalid`
and `ssh_unreachable`.
