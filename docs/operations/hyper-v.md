# Hyper-V

You manage a Hyper-V host from its **Hyper-V** device tab
([ADR-0099](../architecture/adr/0099-hyper-v-management.md)). The tab appears
for a Windows Server (2016 or later) that has the Hyper-V role, when the module
is on for the organization and site (**Windows modules** card) and you hold
`hyperv.view`. The agent runs as SYSTEM, which is all Hyper-V needs on the host
itself. No command on the host is needed.

This release has the host overview, the virtual machine list and a VM's detail page, Tasks, the
lifecycle actions and the Hyper-V events. This page is written area by area, and an area that is not built yet says
"Not yet written". The module is off until an organization turns it on.

## What it does not cover

* Installing or removing the Hyper-V role. That needs a restart. The console
  can install the PowerShell tools only.
* Anything between two computers: live migration and Replica set-up.
* Cluster-managed VMs are read only. Shielded VMs are read only, with no console.
* A full interactive console (mouse, VMConnect).
* Windows Server before 2016, and Windows 10 or 11.

## Overview

The tiles show the number of virtual machines and how many run, the host's
logical processors and its memory. **Host** lists the service state, the
Windows build, whether the hypervisor runs, the default folders for VMs and
disks, the default VM version, NUMA spanning, enhanced session, live migration
and the Replica server. **Volumes** shows the free space of each volume that
holds those folders. EasyRMM keeps free space for the VMs, because Hyper-V
pauses all of them on a full disk.

A notice names each thing that blocks the module:

* **The Hyper-V PowerShell tools are missing.** **Install** adds them (no
  restart). It needs a typed confirm and a fresh sign-in check, and
  `hyperv.manage`.
* **The Hyper-V service is not running**, **the hypervisor is not running**
  (check that virtualization is on in the BIOS), **this computer cannot be
  managed** (Windows Server before 2016), and **cluster node**.

Host settings and Restart Hyper-V service are not yet written.

## Virtual machines

The list shows each VM's state, processors, memory and uptime. Search
by the start of the name, filter by state, and move through the pages. Right-click
a row, or open its **...** menu: it is the same menu everywhere. **Open details**
opens the VM. The menu offers only what the VM's state allows.

| Action | When | Needs | Asks for |
|---|---|---|---|
| Start | off, saved | `hyperv.operate` | nothing |
| Pause | running | `hyperv.operate` | nothing |
| Resume | paused | `hyperv.operate` | nothing |
| Save state | running, paused | `hyperv.operate` | nothing |
| Shut down | running | `hyperv.operate` | the VM's name |
| Restart | running | `hyperv.operate` | the VM's name |
| Turn off | running, paused | `hyperv.operate` | the VM's name and a fresh sign-in check |
| Reset | running | `hyperv.operate` | the VM's name and a fresh sign-in check |
| Delete | off | `hyperv.destroy` | the VM's name and a fresh sign-in check |

Select several VMs to start, pause, resume or save them at once. Actions that ask
for a name are one VM at a time.

* **Shut down** and **Restart** ask the guest through its Shutdown integration
  service. If that service is off or does not answer (a VM with no operating
  system, for example), the answer is "no integration" and nothing is changed. It
  never turns the VM off for you; use **Turn off** for that.
* **Delete** can also delete the VM's disk files. Only the VM's own chain of
  differencing disks goes, leaf first. A parent disk that another VM, a checkpoint
  or another disk uses stays, and so does an ISO. The answer lists what was
  deleted and what was kept, and why.
* A VM that Hyper-V is still working on is refused until the work is done (see
  Tasks). A clustered VM and a shielded VM are read only here.

## VM detail

**Summary** shows the VM's general facts, its processor, memory and security,
its disks and DVD drives, its network adapters and its integration services. A
VM that Hyper-V is working on says so at the top. Screen, Settings, Checkpoints
and Replication are not yet written.

## VM settings

Processor, memory, firmware and security, integration services and metering,
and the disk, DVD and network cards of the other packages. Not yet written.

## Create and import

New VM, import, export and the free-space check. The export, import and move halves are below; the New VM half is written with its own package.

### Export

**Export...** on a virtual machine's menu (and on a checkpoint's) writes the machine to a folder you choose on the computer. The export is made in a hidden staging folder and given its name, `<folder>\<machine name>`, only when Hyper-V has finished, so that folder never holds half an export. A running machine keeps running; its state is captured. The checkpoints of a machine are not exported; to export one, use Export on the checkpoint.

It refuses when the folder is not a local disk folder, when `<folder>\<machine name>` already exists, or when the disk would be left with less than 10 percent or 20 GiB free (Hyper-V pauses every machine on a full disk). If the agent restarts or the computer reboots, the task stops and is shown in Tasks as interrupted: Resume writes the export again, Roll back deletes what was staged.

### Import

**Import** on the list takes the folder of an exported machine (or its `.vmcx` file) and first asks Hyper-V what is in it. The check changes nothing and leaves nothing behind. You see the machine's name, generation and version, each disk and what will be done with it, and what Hyper-V says would stop it. Then you choose:

* **the ID**: keep it, or give the machine a new one. Keeping is not offered while a machine with that ID is on the computer;
* **a switch** for the adapters whose switch is not on this computer, or leave them disconnected;
* and you type the machine's name.

The machine is registered in place: nothing is copied, and its disks are the ones in the export folder. A disk that has no copy in the folder, a disk another machine uses, a file that is not a disk and a physical disk refuse the import and nothing is registered: EasyRMM never attaches a disk from somewhere else. A DVD or floppy image that is not in the folder is detached. Follow the import in Tasks. A planned machine that an interrupted check or import left is listed in Leftovers and can be removed there.

### Move storage

**Move storage...** moves a machine's configuration, disks and checkpoint files to a new or empty folder on the same computer, while it runs. The machine is not changed until Hyper-V reports the move done. The old folder is kept for Leftovers. It refuses a folder the machine is in already, a folder that is not empty, and a disk with too little free space.

What is not proved: Windows Server 2016 to 2022, Server Core and clusters (a clustered machine is refused).

## Checkpoints

Create, rename, apply and delete. Not yet written.

## Switches

Create, rename, change and remove, and the automatic revert when a change
touches an adapter the host uses. Not yet written.

## Disks

New, copy, convert, compact, expand, shrink, merge and delete, and why a disk
in a chain is never deleted. Not yet written.

## Tasks

Long work runs as a Hyper-V job and is followed here: exports, imports, disk
work and checkpoints show while they run and for about five minutes after
(Windows removes a finished task from the host then; an operation keeps its own
record in Tasks for longer). A toast links
to it when you start one.

## When an operation fails halfway

Every operation that changes a host or a VM is a record that the server writes before the job is sent. The host keeps its own
journal of the steps, and a small runner on the host carries long operations, so they survive the agent stopping or the computer
restarting. The Tasks page shows the record, its steps and its percentage (a step's percentage never goes back).

- **Resume, Roll back, Close and Cancel** are actions on the record. Each asks for the VM's name typed in full and a second factor.
  Close marks the entry finished; Roll back puts back what the steps changed.
- **A host that does not answer.** Close the record from the console ("close while the host is away"). The host's own entry is
  marked at its next contact.
- **The hold.** While a record is open, restarts and shutdowns of the host are held: a maintenance window, a patching restart, a
  script that restarts the computer or stops the Hyper-V services. A held one-off run goes only when you press **Run now**. A hold
  ends when you release it, when the operation ends, or when it stalls (no progress for the organization's limit, 8 hours by default,
  1 to 48; there is also a hard ceiling of 7 days), and it raises an alert. A scheduled run goes when the hold ends inside its
  window, and otherwise expires at the window's end.
- **Deleting a VM's files** needs the list of VMs the host has registered, and refuses a file a registered VM uses. A list too
  long for the agent's limit (about 1,600 VMs) is refused with `vm_list_too_large`; nothing is skipped.
- **Moving or retiring.** A computer with an open operation cannot be moved to another organization or retired.
- **Uninstalling the agent** leaves the runner, the journal and the holds while an entry is open.
- Not proven on a real host yet: the replica job types, BITS steps, two hosts on one SMB share, a killed runner and the task's
  restart events, and a list of 1,000 VMs.

## Console

A picture of the VM's screen and keys, for people who hold
`device.remote_desktop`. Every picture and key is a job with two audit rows.
Not yet written.

## Replication

Health and suspend or resume. Setting replication up is later. Not yet written.

## Events and alerts

The agent reads the Hyper-V VMMS and Worker admin logs where they exist (source
`windows.hyperv`, warnings and worse). They show on the Logs page, and the search
preset **Hyper-V virtual machine problems** finds them
([log collection](log-collection.md)). A log detection for a crashed VM
(`hyperv_vm_crashed`, event 18560 or 18590 from the Worker) is off until it is
proven on a real host ([log detections](log-detections.md)).

The alerts for the Hyper-V service stopped, a VM in a critical state, a lost
heartbeat, an old checkpoint and unhealthy replication are not yet written.

## Guest devices

A VM can be proposed as a match for a device in the same organization. You
choose Link or Not this device; nothing is linked silently. Not yet written.

## Who can do what

See [Roles and permissions](../security/rbac.md).
