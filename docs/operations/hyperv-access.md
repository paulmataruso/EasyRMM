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

Choose **Console** on a running virtual machine and click **Open**. The VM's screen opens in a window of its own, at its
sign-in screen or its desktop. You type no account.

How: the host's agent makes a temporary account on the host for this one session, with console access to this one virtual
machine and nothing else, and removes it when the console closes. The account is named `EasyRMM-C-` and eight letters or
digits. Its password is made by the host, is never shown to you, and is kept in memory only for the few seconds it takes to
connect. The audit log records the account's name, never the password.

If the console cannot do this on a host, the dialog says why in one sentence and asks for an account of the host's Hyper-V
Administrators group, as before. That happens on a domain controller (it has no local accounts), when the host's security policy
stops local accounts signing in over the network, when the host's Hyper-V tools lack the access cmdlets, and with an agent that
is too old. **Use another account** is always there if you prefer a saved or typed account. If a host once said it could not,
the dialog remembers that in your browser and opens on the account form; **Use a temporary account** tries again.

If the agent stops while a console is open, the account is removed when the agent starts again, and in any case it stops working
when the session's longest time has passed.

### How long a session stays up

A session has no time limit of its own except the idle time and the longest session of the settings. Behind the scenes the
server pings the host's agent when the session starts and then every 10 seconds, and the agent ends the relay only after 45
seconds with no ping (more than four missed pings). The server also sends the remote desktop service (guacd) a keep-alive
every 5 seconds, so a screen that nobody touches stays connected. Signing out, or ending the sign-in of the person who opened
a session, ends it within 5 seconds.

## Remote desktop through the host

Not yet written.

## The `.rdp` file

Not yet written.

## Installing the EasyRMM agent in a virtual machine

Not yet written.

## Settings

Not yet written. (Idle time, the longest session, the address range of the relay, and whether guest remote desktop may use
the clipboard.)

## What it does not do

Not yet written. (It will list, among others: no session recording; no drive, printing or audio in a console; guests that
cannot be reached.)

## When something is refused

Not yet written. (Each refusal code the console can show, with what to do.)
