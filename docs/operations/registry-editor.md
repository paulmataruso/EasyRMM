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
a secret is masked, and its old data is not kept, so a change to it cannot be
undone.

## Importing a .reg file

**Import .reg** reads a version 5.00 file (UTF-16 or UTF-8) of up to 256 KiB
and 2,000 operations for one hive, shows what it would do, and, after you
confirm, makes it as one change. Links (`hex(6)`) and types the editor does not
write are refused, naming the line. The import stops at the first operation that
is not made; **Undo** on the Changes card puts back what was made.

## What is recorded

The audit log holds `registry.change` (what was asked: the new type, size and
number, string data only on protected keys), `registry.change_result` (the
outcome per item, with before and after; never data of a masked name),
`registry.import`, `registry.change_view`, and `registry.refused`.
Registry values can be secrets, so results and inputs are kept for a limited
time and are read only through functions that check who may.

One change at a time runs on a computer: a change waits while another change or
a hardening apply or undo is running there. Reads never wait. A change waits up
to 15 minutes for an offline computer, then expires and nothing changes.
