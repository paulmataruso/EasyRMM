# Registry editor

A Windows computer's registry can be read and changed from its **Registry**
tab. The design is in
[ADR-0067](../architecture/adr/0067-remote-registry-editor.md). The work is
done by the agent itself, with no PowerShell, so it does not depend on script
policy or on what an antivirus does with scripts.

## Who can do what

| To | You need, on the device's site |
|---|---|
| Open the tab, browse, search, export, list changes | `registry.view` (Technicians and above) |
| Read a result | `job.view_sensitive` as well |
| Create, change and delete keys and values, import, undo | `registry.edit` (Technicians and above) |
| Change a protected key | `registry.edit`, a second factor, and the computer's name typed |
| Reveal a masked value | `registry.view`, `job.view_sensitive` and a second factor |
| Remove a change's data | `registry.edit`, `job.manage` and `job.view_sensitive`, and not the person who made the change |

Read-Only has none of them. The computer's agent must be a build that lists
`builtin.registry.v2`; for an older one the tab reads and the editing buttons
say the agent is too old.

## Changing something

1. Open the key. **New key**, **New value** and **Delete key** are above the
   values; each value has **Edit** and **Delete**.
2. The dialog reads what is there first and names the computer. It sends the
   change with what you saw, so the agent can tell if it changed in between
   ("It changed since you looked: read it again").
3. Confirm. The agent backs up what it will change, makes the change, reads
   it back and says what happened, with the value before and after.

Types you can write: text (`REG_SZ`), text with variables (`REG_EXPAND_SZ`),
a list of text (`REG_MULTI_SZ`), a 32-bit number (`REG_DWORD`), a 64-bit
number (`REG_QWORD`) and bytes (`REG_BINARY`). A value of another type is
shown and not changed. A value is renamed by making the new name and deleting
the old one.

Nothing is forced. Windows' permissions hold: if Windows denies the change,
that is the answer.

The dialog also warns, without stopping you:

- **Set by Group Policy (or another owner).** EasyRMM asks the same reader that
  Windows hardening uses who sets the value. If a policy sets it, it will set it
  back, so your change may not last. Where the reader cannot tell (device
  management, a Configuration Manager client, Group Policy preference items, no
  PowerShell), the dialog says the owner cannot be told and why.
- **Windows hardening set this.** The computer's hardening record lists the value.
  Changing it leaves hardening's undo for it.

### The right-click menu

Right-click a key in the tree (or press the Menu key, or Shift+F10) for Refresh,
New key, New value, Delete key, Import .reg and the two exports, for that key. A
value row has its own menu: Read, Reveal, Edit and Delete. They open the same
dialogs as the buttons.

### What is refused, and what is protected

`SAM`, `SECURITY`, copies of them, and the EasyRMM, EasyPatch and MeshAgent
keys are never read or changed.

**Protected** keys need your second factor and the computer's name typed:
services and the Control keys, boot configuration, `Winlogon`, `Image File
Execution Options`, the `Run` keys, COM class registrations, Defender, `Policies`
(Group Policy sets them back), and deleting any key one or two levels under a
root (such as `HKLM\SOFTWARE`).

### Deleting a key

The dialog says how many keys and values go with it. A key is deleted only if
the agent can back up its whole subtree (up to 1,000 keys and 512 KiB, no
links, every key readable); otherwise it says why and deletes nothing.

## Changes and undo

The **Changes** card lists every change: when, by whom, what, where and the
result. **Data** shows the value before and after (masked values stay
masked; reading it is recorded). **Undo** puts back what the change did from
its backup. It expects the data to be what the change left; if it is not, the
agent says so and **Undo anyway** is offered. Undo is offered while the result is
kept (the job output retention, 30 days by default). A value whose name suggests
a secret is masked. Its old data is kept apart from every result and record, so a
change to it can be undone: that undo needs your second factor, and the data goes
back without being shown.

### Masked values

A value whose name holds `password`, `secret`, `token`, `cred` and the like is shown as
*Masked*, in lists, searches, exports, backups and change views. **Reveal** shows one
value: you confirm with your second factor, the computer sends it once, and the
audit log records who revealed which value (name and size, never the data). The
dialog forgets it when it closes.

A secret you type for a masked value is not kept with the change either: EasyRMM keeps
it apart, sends it to the computer once, and shows it nowhere in the change, the audit
log or the logs.

### Removing a change's data

**Remove data** on the Changes card removes the whole change's data: what was sent,
what the agent kept to undo it, and its masked values. Undo goes with it; the list
keeps what changed and who changed it. It is for a second administrator, for example
when a secret was written by mistake: whoever made the change cannot remove its data.

## One change on several computers

Open **Change on many devices** on the Registry tab (the button, or right-click a key). Or
choose devices in the Devices list and press **Change registry on N devices**, or right-click an
organization, a site or a group in the tree and choose **Change registry**.

Choose what to do: set or delete a value, create or delete a key, or import a .reg file. For an
organization, site or group the dialog counts the devices first: how many will make the change and
which are left out and why (not Windows, no agent, an agent that is too old, a site where you
cannot edit the registry). You need `registry.edit` at each site; the others are left out, not
refused. Press the button, confirm with your second factor, and type the number of devices. If the
group or site changed meanwhile, nothing is sent and the dialog shows the new counts. Devices you
choose one by one are different: if one cannot take the change, nothing is sent and the answer
names it.

Each computer backs up first, makes the change, reads it back and reports; one record per
organization is written. A masked value cannot be set this way (set it on each computer). A
computer that is offline gets the change when it comes back, for up to an hour. The job's page
shows every computer's result and what the devices were chosen by. **Undo on all** (on the job's
page, and after the dialog starts the change) undoes it on every computer where it can, from each
computer's own backup, and lists the ones where it could not. It asks for your second factor and
the number of computers.

The API does the same: `POST /api/v1/registry/bulk-change` (`deviceIds`, or `selection`;
`confirmCount`; `items` or `file`), `POST /api/v1/job-targets/preview` and
`POST /api/v1/jobs/{id}/registry/undo-all` (`confirmCount`).

## Importing a .reg file

**Import .reg** reads a version 5.00 file (UTF-16 or UTF-8) of up to 256 KiB
and 2,000 operations for one hive, shows what it would do, and, after you
confirm, makes it as one change. Links (`hex(6)`) and types the editor does not
write are refused, naming the line; `hex(0)` (`REG_NONE`) is written.

The preview also compares each operation with the computer: *added*, *changed*,
*deleted* or *unchanged*, with the protected keys and the owner and hardening
warnings. It shows the operations first and the differences when the computer
answers; if it cannot be compared with (an older agent, an offline computer), it
says so and you can still import.

The import stops at the first operation that is not made and **puts back what it
already made**, so the computer is as it was. If something could not be put back, it
says so, and **Undo** on the Changes card puts back what was made.

## What is recorded

The audit log holds `registry.change` (what was asked: the new type, size and
number, string data only on protected keys), `registry.change_result` (the
outcome per item, with before and after; never data of a masked name),
`registry.import`, `registry.change_view`, `registry.reveal`, `registry.data_remove`,
and `registry.refused`.
Registry values can be secrets, so results and inputs are kept for a limited
time and are read only through functions that check who may.

One change at a time runs on a computer: a change waits while another change or
a hardening apply or undo is running there. Reads never wait. A change waits up
to 15 minutes for an offline computer, then expires and nothing changes.
