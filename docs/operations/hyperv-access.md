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

Not yet written.

## Settings

Not yet written. (Idle time, the longest session, the address range of the relay, and whether guest remote desktop may use
the clipboard.)

## What it does not do

Not yet written. (It will list, among others: no session recording; no drive, printing or audio in a console; guests that
cannot be reached.)

## When something is refused

Not yet written. (Each refusal code the console can show, with what to do.)
