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
* Moving a virtual machine to another computer (live migration).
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

### Host settings

**Settings** (on the Host card, for `hyperv.manage`) changes three things of the
host, in two groups. Type the computer's name to confirm; only what you
change is sent.

* **Where new files go.** The default folder for virtual machines and for
  virtual hard disks. Each folder must already exist on a local disk and must
  not be a Windows, program or EasyRMM folder; otherwise nothing is changed (all
  folders are checked before the first one is set). Existing virtual machines
  are not moved.
* **Memory.** Whether a virtual machine may use memory from more than one NUMA
  node. A change counts only after the Hyper-V service restarts, so a notice
  with a **Restart Hyper-V service** button appears after you save.

Enhanced session mode has its own switch on the Overview, not here. The old and
the new values are in the audit log. Live migration and Replica
server settings are not changed here yet.

### Restart Hyper-V service

Restarts the Virtual Machine Management service. Virtual machines keep running,
but you cannot manage them for a moment, and every job Hyper-V is running stops
being tracked by it. So EasyRMM refuses while any Hyper-V job is running, while
any EasyRMM operation is open or holds the computer, and on a failover cluster
node (restart the service in Failover Cluster Manager). The refusal says to wait;
nothing is changed. After a restart EasyRMM reads the host, its virtual machines
and its health again by itself.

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

Open a virtual machine and choose **Settings**, or choose Settings from its
menu. There is one card for each area. Each card has one **Save** button, and
saving asks you to type the virtual machine's name. Nothing is changed until
you do. Some settings can be changed while the virtual machine runs and some
cannot. The page disables a field that needs the virtual machine off and says
"Turn the VM off to change this". If you ask Hyper-V for such a change anyway,
it refuses, nothing is changed, and EasyRMM says to turn the virtual machine
off.

**Rename…**, in the virtual machine's menu, changes its name only (the same as
the Name field of Settings). Type the current name to confirm. Folders and files
keep their names, and a replica keeps its own name. A name another virtual
machine on the computer has is refused, as is a rename while a Hyper-V operation
is open on the machine. A clustered virtual machine is not renamed here.

| Setting | While the virtual machine runs |
|---|---|
| Name, notes, what happens when the host starts, the start delay, the checkpoint type, automatic checkpoints | Changes |
| What happens when the host stops | Virtual machine off |
| Processor count, migration compatibility, nested virtualization | Virtual machine off |
| Processor reserve, limit and weight | Changes |
| Dynamic memory on or off | Virtual machine off |
| Static memory size | Only a guest that supports it takes it; otherwise the virtual machine must be off |
| Dynamic minimum and maximum | The minimum can only be lowered and the maximum only raised |
| Dynamic buffer and memory weight | Changes |
| Secure Boot, its template, the boot order, the virtual TPM, the configuration version | Virtual machine off |
| Integration services, resource metering | Changes |

**What it refuses, and what to do.**

* **A clustered or shielded virtual machine.** Manage it in Failover Cluster
  Manager. EasyRMM does not change a shielded one.
* **A virtual machine whose creation was interrupted.** Delete it from the list.
* **Memory that does not fit.** Sizes are in steps of 2 MiB and at least 32 MiB,
  and with dynamic memory the minimum cannot be above the startup size, which
  cannot be above the maximum. The page tells you which number is wrong.
* **A name that another virtual machine already has.** Pick another name.
* **Secure Boot or a virtual TPM on a generation 1 virtual machine.** They exist
  for generation 2 only.
* **Upgrading the configuration version.** It cannot be undone and an older host
  cannot run the virtual machine afterwards. It needs the virtual machine off
  and without checkpoints, and it is refused for one that is already at the
  newest version. Turning the TPM off and upgrading the version need the right
  to delete virtual machines, a fresh second factor, and the name typed.
* **Turning on the TPM.** The key is made on this host, once. A virtual machine
  moved to another host cannot start until the key is moved with it.

**Boot order.** Move an entry up or down and save. Hyper-V lists the entries
it has: network, drive and file. The list changes when disks or network
adapters are added or removed.

**Audit.** Each change is in the audit log with the values before and after, as
text, so a change can be put back by hand.

**Not here yet.** The two location settings (checkpoint folder and smart paging
folder) and the metering numbers. The disk, DVD and network cards of the other
packages are added to this page when those packages arrive.

**Not proven on a real host yet.** These actions were tested on the Hyper-V
of a hosted Windows runner. They have not run on a real Windows Server host.
Windows Server 2016, 2019 and 2022, Server Core and a cluster node are not
proven either.

## Create and import

New VM, import, export and the free-space check. The export, import and move halves are below; the New VM half is written with its own package.

### Export

**Export...** on a virtual machine's menu (and on a checkpoint's) writes the machine to a folder you choose on the computer. The export is made in a hidden staging folder and given its name, `<folder>\<machine name>`, only when Hyper-V has finished, so that folder never holds half an export. A running machine keeps running; its state is captured. The checkpoints of a machine are not exported; to export one, use Export on the checkpoint.

It refuses when the folder is not a local disk folder, when `<folder>\<machine name>` already exists, or when the disk would be left with less than 10 percent or 20 GiB free (Hyper-V pauses every machine on a full disk). If the agent restarts or the computer reboots, the task stops and is shown in Tasks as interrupted: Resume writes the export again, Roll back deletes what was staged.

**Deleting an export.** A finished export is listed in **Leftovers** (in Tasks) with the machine's name and the day, and is deleted there when you no longer need it, with the computer's name typed and a second factor, like any leftover. Only what the export wrote is deleted. It is kept, and Leftovers says why, when:

* a virtual machine, checkpoint or disk uses a file in it (a machine imported from the folder in place uses the export's own files);
* a file was added to the folder, or one was changed since the export;
* it is on a share: EasyRMM cannot tell whether another computer uses a file there;
* it was made before EasyRMM kept a list of an export's files (version 1.0.0-rc.62 and earlier);
* a file is named by the ID of a virtual machine that is registered on another Hyper-V host of the organization (the exported machine moved there).

### Import

**Import** on the list takes the folder of an exported machine (or its `.vmcx` file) and first asks Hyper-V what is in it. The check changes nothing and leaves nothing behind. You see the machine's name, generation and version, each disk and what will be done with it, and what Hyper-V says would stop it. Then you choose:

* **the ID**: keep it, or give the machine a new one. Keeping is not offered while a machine with that ID is on the computer;
* **a switch** for the adapters whose switch is not on this computer, or leave them disconnected;
* and you type the machine's name.

The machine is registered in place: nothing is copied, and its disks are the ones in the export folder. Its configuration, checkpoints and paging file are kept in that folder too, as `Import-VM -Register` does, so keep the folder for as long as you keep the machine; deleting the machine removes its configuration from it. A disk that has no copy in the folder, a disk another machine uses, a file that is not a disk and a physical disk refuse the import and nothing is registered: EasyRMM never attaches a disk from somewhere else. A DVD or floppy image that is not in the folder is detached. Follow the import in Tasks. A planned machine that an interrupted check or import left is listed in Leftovers and can be removed there.

### Move storage

**Move storage...** moves a machine's files to a folder on the same computer that is new or holds no files, while it runs. Choose **Everything** (configuration, disks and checkpoint files) or **Configuration only** (the configuration, the checkpoint settings, the paging file and the guest state; the disks stay where they are). The machine is not changed until Hyper-V reports the move done. The old folder is kept for Leftovers, unless it still holds a disk of the machine. It refuses a folder the machine is in already, a folder that holds a file, a disk with too little free space and a cluster shared volume.

**Move disk...**, in the menu of a drive on the machine's page, moves that one disk to a folder of the same computer; the folder may hold other files, but not one of the disk's name. Move several disks one at a time. A disk that a checkpoint uses is not moved alone: remove the checkpoint first, or move everything.

Both are followed in Tasks. A canceled or failed move leaves the machine where it was, and what the move had written is listed in Leftovers.

### New VM

Virtual machines, New VM opens a wizard of five short steps: name and generation; processors and memory; disk; network and ISO;
Secure Boot, TPM and review. The defaults make a working machine (generation 2, 2 processors, 2 GB, a new 80 GB dynamic disk, Secure
Boot on), so a name is enough and Create is there from the first step.

Create sends one request and closes. The host makes the machine step by step as an operation, which you follow in Tasks:

1. a fixed or copied disk is written to a staging folder (`.easyrmm-partial-...` next to the final name) and then moved into place;
2. the machine is made and marked Incomplete in its notes while it is configured;
3. the mark is removed, and the machine is started if you asked.

A dynamic or differencing disk is made together with the machine. A machine that shows Incomplete was interrupted: in Tasks, Resume
finishes it from where it stopped, and Roll back removes the machine and the disk this operation made. Roll back never deletes an
existing disk, the disk a copy was made from, or an ISO.

What it refuses, and why, before anything is written: a name that is already a machine on the host; a folder, disk, parent or ISO
that is not there or is not allowed (a Windows or program folder, a link); a disk another machine already uses, or a parent that a
machine has attached; a switch that is gone; Secure Boot or a TPM on generation 1; and a disk that would leave the volume with less
free space than Hyper-V's reserve (the larger of 10 percent and 20 GB). Free space already promised to other open operations counts.
A host whose runner cannot be started (for example PowerShell policy `AllSigned`) refuses with the reason and starts nothing.

Import, export and the free-space check for them are in the transfer package's part. Not yet written.

## Checkpoints

A checkpoint is a restore point of one virtual machine. Open the machine and choose the **Checkpoints** view: the checkpoints are drawn as a tree, oldest first,
each under the one it was made from, and **Now** is drawn under the checkpoint the machine runs on. Two checkpoints can have the same name; EasyRMM always
works on the one you clicked, never on a name. A click on the three dots or a right-click opens the checkpoint's menu.

**Create checkpoint** (in the machine's menu) is one click: it makes a checkpoint named `EasyRMM <date> <time>` of the kind the machine is set to make. The
view says which kind that is. A *Production* checkpoint asks the guest to save its data and keeps no memory; a *Standard* checkpoint keeps the running state,
memory included. The task is handed to Hyper-V and shows in Tasks. If the disk the checkpoint lives on is nearly full, the answer says so; that is a warning,
not a refusal, but Hyper-V pauses every machine on a full disk. It refuses when checkpoints are turned off for the machine, and for a clustered machine.

**Rename** changes only the name. **Go back to this checkpoint** returns the machine to how it was and turns it off. Changes made since then are lost,
so the dialog saves the current state as a new checkpoint first (on by default; switch it off to skip that). A running machine is turned off first, like
pulling the plug. If the steps are interrupted (a restart of the host, for example), Tasks offers Resume, which continues, and Roll back, which returns to
the state that was saved. Roll back never deletes a checkpoint. **Delete** removes one checkpoint; **Delete with everything after it** removes it and
all that was made from it. A deleted checkpoint is a lost restore point, so both need the checkpoint's name typed and the extra sign-in. Hyper-V merges
the disks afterwards, which can take a while and needs free space; the merge is never canceled.

Checkpoints of kind *Replica* belong to Replica and are not changed here. A *Recovery* checkpoint was made by a backup product, which may need it: the
dialogs warn before you delete or go back to one. Create and rename need the Operate permission; go back and delete need Destroy.

What is not proven: Windows Server 2016 to 2022, Server Core and a cluster were not run (a clustered machine is refused). The kind a Production checkpoint of
a guest reports is read by the first real-machine proof.

## Switches

The **Switches** section of the Hyper-V tab lists the host's virtual switches: name, type, how many virtual machines
are on it, the physical adapter an external switch is bound to, and notes. Below it, the host's physical network
adapters and whether each has a link.

**Create switch** makes a **private** switch (only the virtual machines on it can talk to each other) or an
**internal** one (the virtual machines and this computer can talk to each other; it does not reach the network). It
needs no typed confirmation. The name must not hold `* ? [ ] \` \ / : " < > |`, and a name that exists already (in any
letter case) is refused.

**Change** (the row's menu, or a right-click) renames a switch, edits its notes, or changes it from private to
internal and back. You type the switch's name to confirm. Changing an internal switch to private takes this computer
off the switch, and the dialog says so.

**Remove** needs the destroy permission, the switch's name typed and a fresh sign-in check. It is refused while any
virtual machine has an adapter on the switch: the dialog says how many, and the way out is to connect those adapters
to another switch or disconnect them (the VM's Network card). Removing an internal switch also removes the host
adapter that belongs to it.

**External switches** are listed but not made, changed or removed here yet. They bind to a physical adapter, and a
wrong change can cut the computer off from its own network (and from EasyRMM). They come in the next release, with an
automatic revert. Nothing in this section creates, binds, unbinds or re-shares an external switch, so the computer
stays reachable.

**A cluster node.** A switch must have the same name on every node of a failover cluster. On a node, a created switch
carries a reminder to make the same switch on the others, and a switch is not renamed or removed here: make that
change with Hyper-V Manager on each node.

### A virtual machine's adapters

A VM's **Network** card (in its Settings) lists its adapters with the switch, MAC address and VLAN. **Add network
adapter** is also in the VM's menu.

* **Add** puts a new adapter on the VM, connected to a switch or not. A Generation 2 VM takes one while it is off or
  running; a Generation 1 VM only while it is off ("Turn the VM off to change this").
* **Change** connects the adapter to another switch, or disconnects it; sets an access VLAN (1 to 4094) or none;
  sets a static or a dynamic MAC address; and turns MAC address spoofing, DHCP guard and router guard on or off. What
  you leave on "Leave as it is" is not sent. A VLAN, the switch and the guards change while the VM runs; **a static or
  dynamic MAC address needs the VM off**, because Hyper-V does not change an address under a running guest.
* **Remove** takes the adapter away; the guest loses that connection.

Each of the three needs the VM's name typed. A clustered VM is not changed (Failover Cluster Manager owns it).

What it refuses, and what to do: a switch that is gone (`switch_missing`: the list is read again by itself), a switch
renamed since you opened the dialog (`switch_renamed`), a name that is taken (`exists`), a switch in use
(`switch_in_use`), an external switch (`external_switch`, `external_type_change`), and a cluster node
(`clustered_host`).

What is not proven yet: Windows Server 2016 to 2022, Server Core, and a cluster node (only the hosted Windows runner
and Server 2025 have run these scripts).

## Disks

The Disks section lists the disk files of one folder of the host (the default
virtual hard disk folder, or one you choose with Choose folder): .vhdx, .vhd,
checkpoint (.avhdx) and DVD image (.iso) files. Each row says what the file is
and who uses it, or marks it **Unused**. The row's menu (also the right-click
menu, and the menu of the same disk in a machine's Hard drives card) has the
actions that fit the file.

* **New disk**: dynamic (grows as it fills), fixed (takes all its space now) or
  differencing (keeps only the changes on top of a parent disk). The size is in
  whole megabytes, gigabytes or terabytes.
* **Copy** and **Convert** write a new file next to the original, which stays.
  A differencing disk is converted, not copied, to get one independent disk.
* **Compact** gives back space the guest has freed, for a dynamic or
  differencing disk that nothing uses. Pretrimmed fits a guest that has trimmed
  its free space; Prezeroed fits one that has filled it with zeros.
  EasyRMM never opens the disk to look inside the guest.
* **Make larger** works while the machine runs for a .vhdx on a SCSI controller;
  otherwise turn the machine off first. Extend the partition in the guest
  afterwards. **Make smaller** needs a .vhdx that nothing uses and that has a
  partition (Hyper-V names no minimum size for a disk with none), and no less
  than that minimum.
* **Merge into parent** writes a differencing disk into its parent; the
  differencing disk's file is gone when it ends.
* **Delete** removes one .vhd, .vhdx or .iso file.

Copy, convert, compact, resize and merge are operations: the dialog says
"Started" and Tasks follows the job. A disk that is being written goes to a
staging folder next to its final name (`.easyrmm-partial-...`) and is moved to its name
only after Hyper-V finished it, so a stop never leaves half a disk under the
name. Nothing here ever cancels a job.

**Why a disk in a chain is never deleted, merged, shrunk or compacted.** A disk
is in a chain when a machine, a checkpoint or a DVD drive uses it, or when
another disk has it as its parent. Changing or removing it would damage every
disk that depends on it. EasyRMM reads every machine, every checkpoint and every
differencing disk in the folder again at the moment of the change, and refuses
(`in use`, `is the parent of another disk` or `used by a checkpoint`) when
anything reaches the file. A differencing disk outside the folders of the
host's machines and outside the folder you are looking at, which no machine
uses, is not found, so its parent can look unused; the section says so. An
.avhdx belongs to its checkpoint and is never deleted here.

On a machine's page, the Hard drives card attaches a disk to the next free slot
(SCSI; a generation 1 machine that is off uses IDE while it has a free slot),
and detaches one (the file stays; never the disk the machine starts from).
The DVD drives card puts an image in a drive, ejects it, and adds a drive when
there is none (a generation 1 machine only while it is off).

## Tasks

Long work runs as a Hyper-V job and is followed here: exports, imports, disk
work and checkpoints show while they run and for about five minutes after
(Windows removes a finished task from the host then; an operation keeps its own
record in Tasks for longer). A toast links
to it when you start one.

## When an operation fails halfway

**Leftovers** lists what operations left on the computer, and the finished exports, each path once. A path that several
operations left says so ("Left by 2 operations"), and deleting it settles all of them.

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

Hyper-V Replica keeps a copy of a virtual machine on a second host. Set it up in
the **Replication** section of the receiving host (**Allow this host to receive
replicas**), then from the virtual machine (**Replicate...**). It runs over
Kerberos and HTTP, which is not encrypted on the network, so an organization
administrator must allow it first.

A virtual machine's **Replication** view shows the state the computer reports
and offers only what that state allows:

| Button | Where | What it does |
|---|---|---|
| Suspend | Primary, replicating | Stops sending changes until you resume |
| Resume | Primary, suspended or in error | Carries on. If Hyper-V then asks for a resynchronization, the button for it appears |
| Resynchronize | Primary waiting to be resynchronized | Compares both copies and sends what differs. It can take long |
| Test the replica | Replica | Makes a separate test virtual machine |
| Planned failover, part 1 and 2 | Primary, then replica | Moves the virtual machine to the replica host with nothing lost |
| Fail over, the primary is down | Replica, replicating | Runs the virtual machine on the replica host when the primary host is gone (below) |
| Complete the failover | Replica that has failed over, not yet completed | Makes the failover final. It cannot be undone |
| Roll back the failover | Replica that has failed over, not yet completed | Turns the virtual machine off on the replica host and discards what it wrote there; the replica waits again |
| Reverse the replication | Replica that has failed over | The old primary becomes the replica |
| Remove the replication | Primary or replica | Ends replication. No virtual machine or file is deleted |

On a replica, **Recovery points** lists the earlier states the replica keeps.

Suspend, Resume, Resynchronize and Remove are refused while a planned failover of
the virtual machine is in progress.

**Recover a switch-over that stopped half way.** If part 2 stops after the
failover began and before the replication was reversed, its row in **Tasks**
offers **Recover...**. It rolls the failover back on the replica host and then
cancels the preparation on the primary. You confirm once, with the virtual
machine's name; both requests are checked and audited as usual. Keep the window
open until it finishes. If you close it after the roll back, cancel the failover
from the primary's Replication view.

**When the primary host is down.** **Fail over, the primary is down...** raises
the replica on its host from the latest recovery point or an older one. It is
for a primary host that is really gone: if it is in fact running, Hyper-V pauses
the virtual machine there, and two copies have run. EasyRMM refuses it unless
all of these hold: the primary's agent has not been in touch for 10 minutes; the
server sends the primary a read and it is not taken within 20 seconds; the
replica is replicating; this host can open the virtual machine's TPM. You
confirm by typing `SPLIT-BRAIN <name>`. Check the running copy, then
**Complete the failover** (final) or **Roll back the failover** (the copy that
ran is turned off and what it wrote is lost).

**When the old primary comes back** it may start its copy by itself. EasyRMM
raises the critical alert **Hyper-V split brain** on both hosts and shows a
banner. Nothing is turned off for you. On the old primary, **Turn off the copy
here...**, then **Remove the old copy...**: it removes that copy from Hyper-V
and keeps its disks, which are listed in Leftovers. Only then can the replica
host **Reverse the replication** to protect the virtual machine again; it starts
the first copy to the old primary itself.

Not yet proven on real hosts: Suspend, Resume, Resynchronize, the recovery point
list and Recover.

## Cluster

On a node of a failover cluster, the **Cluster** section shows the cluster as that node sees it: its nodes and their state, the computer of EasyRMM each node is (found by name; a node without an EasyRMM agent says so), the virtual machine roles with their owner node and state, and the cluster shared volumes with their free space and whether access to them is redirected. It also says when a Cluster-Aware Updating run is in progress. A value the node cannot read is shown as unknown. The section only reads; a clustered virtual machine is still changed in Failover Cluster Manager. It needs the Windows feature Failover Cluster Module for Windows PowerShell on the node.

## Events and alerts

The agent reads the Hyper-V VMMS and Worker admin logs where they exist (source
`windows.hyperv`, warnings and worse). They show on the Logs page, and the search
preset **Hyper-V virtual machine problems** finds them
([log collection](log-collection.md)). A log detection for a crashed VM
(`hyperv_vm_crashed`, event 18560 or 18590 from the Worker) is off until it is
proven on a real host ([log detections](log-detections.md)).

Six alerts read the host's health, which EasyRMM reads every hour (and when you
open the tab). Each alert names only the virtual machines, never paths or
settings. A reading that is old, or taken while the service is stopped, changes
nothing: an alert that is open stays open and none is opened from it.

| Alert | Raised when | Starts as |
|---|---|---|
| Hyper-V service stopped | The Virtual Machine Management service has been stopped for 10 minutes | Critical, on |
| Virtual machine in a critical state | A virtual machine is in a state ending in *critical* (running-critical, off-critical and the like), usually because its storage failed | Critical, on |
| Virtual machine lost its heartbeat | A **running** virtual machine's heartbeat reads *lost communication* for 60 minutes. *No contact* (a guest that has not started yet, or has no integration services) does not count | Warning, on |
| Checkpoint kept too long | A virtual machine has a checkpoint older than the policy's days (1 to 100, 7 by default). The oldest of each type counts; the checkpoints of a replica do not | Warning, on |
| Replication unhealthy | A virtual machine's replication health is *critical*. It does not apply to a host with no replicating virtual machine | Critical, on |
| Virtual machine set to start is off | A virtual machine set to **start** with the host has been off for 60 minutes. Off by default: a machine is often turned off on purpose | Warning, **off** |

The policies are made once for each organization when the Hyper-V module is first
turned on there, and are changed on the **Policies** page like any other
([alerts](alerts.md)). The health shows at most 20 virtual machines for each
condition, with the full count.

## Guest devices

A VM can be proposed as a match for a device in the same organization. You
choose Link or Not this device; nothing is linked silently. Not yet written.

## Who can do what

See [Roles and permissions](../security/rbac.md).
