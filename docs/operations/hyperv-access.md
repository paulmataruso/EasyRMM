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

Not yet written.

## Remote desktop through the host

Not yet written.

## The `.rdp` file

Not yet written.

## Installing the EasyRMM agent in a virtual machine

Right-click a virtual machine and choose **Install EasyRMM agent**. This release installs in **Windows** machines. A
Linux machine comes in a later release; the dialog says so before it asks for anything.

**Needs a network path from the virtual machine to the EasyRMM server.** There is no offline mode.

**What the button does.**

1. It reads what Hyper-V knows about the machine (its name, system and addresses). Nothing is typed yet.
2. You pick the site, confirm the server address and type an account of the machine: a local or cached domain account
   with a password. You press **Check**. The check goes in through PowerShell Direct and looks at the machine: it can
   reach the server, no agent is there yet, and PowerShell Direct works. If a step is red, the dialog names the step and
   the address.
3. You press **Install**, type `install:` and the machine's name, and give your second factor. The host starts the
   installer inside the machine and the dialog shows each step until the new device is enrolled.
4. The new device is linked to the machine. The link says "needs a check" until the device's serial number or network
   address matches the machine's. If they do not match, the link stays a proposal for you to decide.

Closing the dialog does not stop the install. **Cancel** ends it before the agent enrolls. **Clean up** (you type the
account again) removes what a failed install left, by its install number, and never a working agent.

**What it needs.**

* A Windows 10 or Server 2016 machine, or newer, that is **running** and past its first sign-in set-up.
* An account of the machine with a password. A Microsoft account does not work.
* `hyperv.manage` on the host and `enrollment.manage` at the site you choose, a site of the host's organization.
* A machine that is **not** already linked to an enrolled device. The menu line is shown but off, with the reason, when the
  machine is not running or is already linked.

**What it never does.**

* It never keeps the account's password, and never keeps the install token. The token works once, for one hour, and is
  revoked when the install ends in any way.
* It never writes a password or token into a command line, a log, the audit trail or the machine's disk after the install.
* It never touches a machine that has another operation open, and while an install is open it refuses to stop, restart,
  save, reset or delete that machine (`agent_install_running`).
* It never installs by itself: each install is one click, one typed confirmation and one second factor.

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
open in that machine: cancel it or wait for it to end).
