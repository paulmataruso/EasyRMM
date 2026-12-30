# Hyper-V failure safety: the shared contract (phase 0c)

Read by two builders who work in parallel and never see each other's code:

* **Host side:** `feat/hyperv-safety-host` (W1-S-host). PowerShell: runner, journal, hvlib hunks, the `ops/` actions,
  host-side hold checks, EasyPatch `RestartHandler`, uninstall rule.
* **Server side:** `feat/hyperv-safety-server` (W1-S-server). Go: records, gate, watcher, holds, alerts, blockers, web.

Source: `HYPERV_PLAN.md` §1b (failure safety), §2 "Phase 0c", §4's operations table, §5b. Where this file and the plan
differ, this file wins, and the difference is listed in "Decided in review" at the end. If either builder finds this
file wrong or too thin, they change it on `int/hyperv` in a small commit and tell the other side. They do not diverge
silently.

## 0. Conventions used everywhere

* **Times** are UTC ISO-8601 with `Z` and millisecond precision: `2026-12-05T14:03:22.418Z`.
* **A time is only compared with a time from the same clock.** Journal and hold times are the host's clock. Record
  times (`created_at`, `hold_started_at`, `last_progress_at` on the server) are the server's clock. The server never
  compares a host time with its own clock, and the host never compares a server time with its own. Where the server
  needs a "last progress" it uses the change in the journal's `revision`/step values between two reads, stamped with
  its own clock when it saw the change.
* **Durations** are integer seconds. **Sizes** are integer bytes. **Percent** is an integer 0 to 100.
* **IDs.** `opId`, `vmId` and checkpoint IDs are lower-case GUID text without braces (a volume's key is its lower-case drive letter, section 4)
  (`3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22`). `opId8` is its first 8 characters. `jobId` is the job's `InstanceID`
  text, exactly as Hyper-V returns it (case kept), and is the join key between a job and a record.
* **JSON.** UTF-8, camelCase keys. Unknown keys are ignored by readers (add-only schema). A missing optional key and
  `null` mean the same.
* **Result envelope** is the existing winmod one (`winmod.go`): one last line `EASYRMM-WINMOD-RESULT-V1 {ok,
  version, data, error}`. A refusal is `{ok:false, error:{code, message}}`. A code matches `^[a-z][a-z0-9_]{0,39}$`.
  The message is plain English, at most 500 characters, display only: nobody branches on it. **A structured result is
  at most 64 KiB** (`MaxResultBytes`), so `op_status` trims itself (section 2.4).
* **Registry root on the host:** `HKLM:\SOFTWARE\EasyRMM\HyperV\`, with sub-keys `Ops\`, `Tombstones\`, `Hold\`.
  Files: `%ProgramFiles%\EasyRMM\HyperV\`.
* **Mutexes** (all `Global\`): `EasyRMM-HyperV-Journal` (every journal, tombstone and hold writer), 
  `EasyRMM-HyperV-Runner` (one `hvrun` process).
* **Exit code 3** is "held by a Hyper-V operation": used by maintenance and library scripts. **Exit code 9** is the
  runner task's inline check failing (owner, DACL or SHA-256 mismatch).

## 1. The journal, version 1

### 1.1 Where and how it is stored

* One key per operation: `HKLM:\SOFTWARE\EasyRMM\HyperV\Ops\<opId>`. It has **one value, `entry`** (REG_SZ), holding the
  whole entry as one compact JSON document (at most 256 KiB). One value means a write is all-or-nothing.
* Written through `Microsoft.Win32.RegistryKey` (`SetValue`), **followed by `Flush()`**, **while holding the journal
  mutex**. Every writer takes the mutex: starting scripts, the runner, work tasks, request actions
  (`op_resume`, `op_rollback`, `op_close`, `hold_release`).
* Every write sets `revision = revision + 1` and `bootTime` = the host's `Win32_OperatingSystem.LastBootUpTime` at the
  time of the write, and refreshes `updatedAt`.
* The starting script creates the key **only if it does not exist**, under the mutex. If it exists, the script
  returns `already_started` and changes nothing.
* **Tombstones:** `HKLM:\SOFTWARE\EasyRMM\HyperV\Tombstones\<opId>`, one value `tombstone` (REG_SZ, JSON, section 1.5).
* **Holds:** `HKLM:\SOFTWARE\EasyRMM\HyperV\Hold\<opId>`, one value `hold` (REG_SZ, JSON, section 3).
* **Pruning (runner only):** never an entry in state `starting`, `running` or `interrupted`. An ended entry stays in
  full for 30 days after `endedAt`, then is replaced by a tombstone, which stays 365 days after `endedAt`, then is
  deleted. A pruning pass runs once an hour and at runner start.

### 1.2 Entry fields

| Field | Type | Meaning |
|---|---|---|
| `journalVersion` | int | Schema version of this entry. **1** for this contract. Add-only: a later version adds keys, never renames or retypes one. `hvrun` reads every version it has ever shipped (a fixture per version). |
| `runnerJournalVersion` | int | The `journalVersion` the runner that started the entry understands. Set at creation, never changed. The runner refuses (marks `interrupted`, safeState text "runner too old") an entry whose `journalVersion` is higher than its own. |
| `opId` | string | The idempotency key the console made (a UUID). Same as the key name. |
| `kind` | string | The sequence: `create`, `apply`, `import`, `iso_finish`, `write` (any one-step writing job: copy, convert, export, vhd_create fixed, fetch; its steps are `job` then `promote`), `storage_move`, `vm_delete`, `job` (one-step non-writing job: `checkpoint_create`, `checkpoint_delete`, merge, compact, expand, shrink), `check` (`import_check`). |
| `action` | string | The winmod action that started it, e.g. `vm_create`. |
| `vmId` | string or null | The VM's ID, when known at the start. A VM made by the operation is added as an output when it exists. |
| `vmName` | string or null | The VM's name at the start, for display only. Never used to find the VM. |
| `hostName` | string | The host's computer name, for display and for `hold_release`'s typed confirm. |
| `parts` | string[] | Short labels of what the operation touches, for display: e.g. `["disk","vm"]`. |
| `params` | object | The validated parameters the starting script accepted (paths as given, sizes, flags). Never contains `_`-prefixed server-only parameters, and never a secret. |
| `state` | string | Entry state, section 6.1: `starting`, `running`, `interrupted`, `succeeded`, `failed`, `canceled`, `rolled_back`, `abandoned`. |
| `direction` | string | `forward` or `rollback`. `rollback` while `op_rollback` is being carried out. |
| `safeState` | object | `{code, text}`. `code` is the machine key `<kind>.<step name>` or `<kind>.after.<step name>` where the operation is safely paused (e.g. `apply.after.checkpoint`). `text` is the plain-English safe-state sentence for the table in plan §1b.5, for the step the entry is at. Rewritten on every step change. The server shows `text` as given. |
| `epoch` | int | Starts at **1**. Raised by 1 each time a Resume, Roll back or Close is accepted. Section 6.3. |
| `revision` | int | Starts at 1, raised by 1 on every write. A reader that sees `revision` go down knows the entry was rolled back (a lost write). |
| `bootTime` | time | The host's last boot time when this revision was written. |
| `stepsSha` | string | Lower-case SHA-256 hex of the steps file this entry runs on. The file is `<package>-steps-<sha8>.ps1`, kept while any open entry names it. |
| `hvrunSha` | string | Lower-case SHA-256 hex of the `hvrun` file that started the entry (informational). |
| `createdAt` | time | The starting script wrote the entry. |
| `ackAt` | time or null | **The runner's acknowledgement.** Null until the runner has seen the entry and set it (under the mutex, with a flush). The starting script waits up to 15 s for it (section 6.4). |
| `startedAt` | time or null | When the first step went to `starting`. |
| `updatedAt` | time | Time of the last write. |
| `lastProgressAt` | time | The last time a step's percent, bytes, drain count or state changed. Also copied into the host hold. |
| `endedAt` | time or null | Set when `state` becomes terminal (`succeeded`, `failed`, `canceled`, `rolled_back`, `abandoned`). |
| `percent` | int | Whole-operation percent: steps done plus the running step's percent, weighted equally. |
| `steps` | object[] | Section 1.3. |
| `outputs` | object[] | Section 1.4. Everything the operation made or may leave behind, **written before the step that creates it runs**. |
| `closedBy` | object or null | Set by `op_close`: `{at, housekeeping}` (`housekeeping` is true when the server sent it on its own). |
| `error` | object or null | `{code, message}`: why the entry is `failed`, `interrupted` (an error cause), or `canceled`. Interruptions by a boot use code `host_restarted`; by a runner kill, `runner_stopped`; a job that vanished, `job_vanished`; a lost write, `journal_rolled_back`. |
| `runner` | object | `{pid, startedAt}` of the runner that last wrote. Informational. |

### 1.3 Steps

`steps` is an ordered array. The list is fixed when the entry is created (the steps file defines it); a step is never
added or removed later.

| Field | Type | Meaning |
|---|---|---|
| `index` | int | 0-based position. |
| `name` | string | Machine name, from the sequence's list (section 6.6 gives the names). |
| `title` | string | Plain-English title for the console ("Copy the disk into the staging folder"). |
| `state` | string | `pending`, `starting`, `running`, `done`, `failed`, `interrupted`, `skipped`, `rolled_back`. Section 6.2. |
| `writing` | bool | True if the step writes a file that must be promoted. Such a step is `done` **only** when the runner saw its job at `JobState` 7 with `ErrorCode` 0. |
| `atomic` | bool | True if VMMS's change is atomic and the effect check may decide the step (state change, `CreateSnapshot`, `ApplySnapshot`, `RealizePlannedSystem`, storage move, merge, `promote`). |
| `onFail` | string | `end` (the entry becomes `failed` or `canceled`; only recorded leftovers remain) or `interrupt` (the entry becomes `interrupted`; Resume and Roll back are offered). Default `interrupt`. |
| `rollback` | string or null | Name of the rollback routine for the step (in the steps file), or null when there is nothing to undo. `op_rollback` runs these in reverse, from the safe state. |
| `jobId` | string or null | The job's `InstanceID`, written (flushed) **right after** the job is started and before the step is marked `running`. Null for steps with no job. |
| `jobKind` | string or null | `vmms` (any `CIM_ConcreteJob` subclass), `bits`, `cluster`, or null. |
| `startingAt` | time or null | Written (flushed) when the step goes to `starting`, before anything is started. Used to find a job that lost its ID (`TimeSubmitted` >= `startingAt`, to the second: Hyper-V reports `TimeSubmitted` in whole seconds). A Resume keeps it: the step's `Find-Step-K-N` (if any) is asked, on attempt 2 and later, before a new `startingAt` is written (ADR-0115, as built). |
| `await` | bool | True for the step a pair's receive waits at (ADR-0115 section 1.2). It starts no job and no work: its `Invoke` function is optional, its `Test` function is asked every pass until `done` (or `failed`), and its `Get-Progress-K-N` function's `{bytes, total}` is written to `progress` (with `percent`, at most 99) only when `bytes` grew, which moves the hold's `lastProgressAt`. Only the effect, a failure, `op_pair_end`, a boot or a stopped runner ends it. |
| `attached` | bool | Set when a Resume found the step's own job again by `Find-Step-K-N` (its ID had been lost) and watches it by that ID instead of starting the step a second time. |
| `startedAt`, `endedAt` | time or null | |
| `percent` | int | The job's last percent. |
| `progress` | object or null | Free progress numbers for the console: `{bytesDone, bytesTotal}` (BITS, copy) or `{drained, total}`. |
| `job` | object or null | The runner's last read of the job by ID: `{found, jobState, percent, errorCode, errorDescription, readAt}`. `jobState` is the CIM `JobState` integer (7 Completed, 8 Terminated, 9 Killed, 10 Exception, and so on). |
| `work` | object or null | When the step runs as a work task: `{task: "EasyRMM Hyper-V work <opId>", startedAt, state}`; `state` is `running`, `done` or `failed`. |
| `attempt` | int | 1 at first. Raised each time `op_resume` starts the step again (a writing step deletes its staged output first). |
| `error` | object or null | `{code, message}`. |
| `outputs` | int[] | Indexes into the entry's `outputs` that this step produced (or will produce). |

### 1.4 Outputs

`outputs` is an array of records. A step adds its outputs (state `planned`) **before** it writes, flushes, and sets
them to `exists` after it has seen the effect. Nothing is removed from the array. `Remove-FileSafely` and the
leftovers actions may set `gone`.

| Field | Type | Meaning |
|---|---|---|
| `index` | int | Position in `outputs`. |
| `kind` | string | `stagingFolder`, `stagedFile`, `file`, `folder`, `vm`, `plannedVm`, `checkpoint`, `bitsJob`, `task`, `holdKey`. |
| `value` | string | A path (`stagingFolder`, `stagedFile`, `file`, `folder`) or an ID (`vm`, `plannedVm`, `checkpoint`, `bitsJob`) or a task name. |
| `step` | int | The step index that produces it. |
| `state` | string | `planned`, `exists`, `promoted` (a staged file now at its final name), `gone`. |
| `leftoverCandidate` | bool | True if, when the operation ends without it being used, the item is a leftover candidate for `leftovers_list` (section 7.9). Staging folders and partial files, planned VMs, BITS jobs: true. Final results: false. A storage move records **both** its source folder and its target folder with true. |
| `size` | int or null | Bytes, when known. |

### 1.5 Tombstone

```json
{ "journalVersion": 1, "opId": "...", "kind": "write", "action": "vhd_copy", "vmId": null,
  "state": "succeeded", "endedAt": "2026-11-30T10:12:44.002Z", "epoch": 3, "tombstonedAt": "2026-12-30T04:00:00.000Z" }
```

`state` is one of the terminal states. Tombstones carry nothing else.

### 1.6 A complete example (an `apply` operation interrupted by a host restart, after step 2)

```json
{
  "journalVersion": 1,
  "runnerJournalVersion": 1,
  "opId": "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22",
  "kind": "apply",
  "action": "checkpoint_apply",
  "vmId": "9b1c0e44-6f0a-4e0b-8a52-2c7d1f3a9e10",
  "vmName": "sql-prod-01",
  "hostName": "HV1",
  "parts": ["checkpoint", "vm"],
  "params": { "checkpointId": "c0a7f3d2-1e8b-4b59-9d3c-77a1e2f4b6c8", "saveCurrent": true },
  "state": "interrupted",
  "direction": "forward",
  "safeState": {
    "code": "apply.after.turn_off",
    "text": "The VM is off. Its state before the apply is saved in checkpoint \"Before applying Patch-Tuesday\". Resume applies the checkpoint. Roll back applies the saved checkpoint, which puts the VM back as it was, off."
  },
  "epoch": 1,
  "revision": 14,
  "bootTime": "2026-12-05T13:58:40.000Z",
  "stepsSha": "5c0d3a8e91b7f26a4d1e0b9c3a7f58e2d6b41c90a3e7f5d28b6c1a04e9f3d7b2",
  "hvrunSha": "a41e6b0c7d92f358e1a06c4b9d3f7e25b80c1d6a4f93e72b5c08d1a6f4e37b90",
  "createdAt": "2026-12-05T13:55:01.100Z",
  "ackAt": "2026-12-05T13:55:03.512Z",
  "startedAt": "2026-12-05T13:55:03.700Z",
  "updatedAt": "2026-12-05T13:58:52.240Z",
  "lastProgressAt": "2026-12-05T13:57:30.915Z",
  "endedAt": null,
  "percent": 66,
  "steps": [
    { "index": 0, "name": "checkpoint", "title": "Make a checkpoint of the VM as it is now", "state": "done",
      "writing": false, "atomic": true, "onFail": "end", "rollback": null,
      "jobId": "Microsoft:6D2A7B0C-0E1A-4E3F-8A2B-1C9D4E5F6A70", "jobKind": "vmms",
      "startingAt": "2026-12-05T13:55:03.700Z", "startedAt": "2026-12-05T13:55:03.810Z", "endedAt": "2026-12-05T13:56:41.020Z",
      "percent": 100, "progress": null,
      "job": { "found": true, "jobState": 7, "percent": 100, "errorCode": 0, "errorDescription": "", "readAt": "2026-12-05T13:56:41.020Z" },
      "work": null, "attempt": 1, "error": null, "outputs": [0] },
    { "index": 1, "name": "turn_off", "title": "Turn the VM off (it was running)", "state": "done",
      "writing": false, "atomic": true, "onFail": "interrupt", "rollback": null,
      "jobId": null, "jobKind": null, "startingAt": "2026-12-05T13:56:41.500Z", "startedAt": "2026-12-05T13:56:41.620Z",
      "endedAt": "2026-12-05T13:57:30.915Z", "percent": 100, "progress": null, "job": null,
      "work": null, "attempt": 1, "error": null, "outputs": [] },
    { "index": 2, "name": "apply", "title": "Apply the checkpoint", "state": "interrupted",
      "writing": false, "atomic": true, "onFail": "interrupt", "rollback": "apply_saved_checkpoint",
      "jobId": null, "jobKind": null, "startingAt": "2026-12-05T13:57:31.200Z", "startedAt": null,
      "endedAt": null, "percent": 0, "progress": null, "job": null,
      "work": null, "attempt": 1,
      "error": { "code": "host_restarted", "message": "The host restarted while this step was starting." }, "outputs": [] }
  ],
  "outputs": [
    { "index": 0, "kind": "checkpoint", "value": "e5d4c3b2-a190-4f87-8c6d-5b4a39281706", "step": 0,
      "state": "exists", "leftoverCandidate": false, "size": null }
  ],
  "closedBy": null,
  "error": { "code": "host_restarted", "message": "The host restarted. Nothing was started again." },
  "runner": { "pid": 4812, "startedAt": "2026-12-05T13:58:50.000Z" }
}
```

## 2. `op_status`: result shape

`op_status` is tier 0, a read, **changes nothing** (it never arms the runner, never writes the journal or a hold).
It is also an hourly `Schedule` with no parameters. It returns everything the server needs to settle, adopt and
hold.

### 2.1 Parameters (all optional)

| Parameter | Type | Meaning |
|---|---|---|
| `opIds` | text: up to 50 operation IDs, comma-separated | Return these entries and tombstones **in full** (with steps and outputs), ended or not. |
| `since` | int | Not used in version 1. Reserved. |

With no parameters: every open entry (`starting`, `running`, `interrupted`) in full, every entry ended within 30 days
as a **summary** (no `steps`, no `outputs`, a `stepCount`), every tombstone, every hold.

### 2.2 Result

```json
{
  "schemaVersion": 1,
  "generatedAt": "2026-12-05T14:03:22.418Z",
  "hostName": "HV1",
  "bootTime": "2026-12-05T13:58:40.000Z",
  "runner": {
    "armed": true,
    "folderOk": true,
    "taskPresent": true,
    "taskEnabled": true,
    "filesOk": true,
    "running": true,
    "pid": 4812,
    "hvrunSha": "a41e6b0c7d92f358e1a06c4b9d3f7e25b80c1d6a4f93e72b5c08d1a6f4e37b90",
    "journalVersion": 1,
    "reason": null
  },
  "entries": [ { "...": "an entry as in section 1.2, with detail:'full' and the extra field below" } ],
  "tombstones": [ { "journalVersion": 1, "opId": "...", "kind": "write", "state": "succeeded",
                    "endedAt": "2026-11-30T10:12:44.002Z", "epoch": 3, "tombstonedAt": "2026-12-30T04:00:00.000Z" } ],
  "holds": [ { "opId": "3f2a9c1e-5b7d-4c2e-9a41-0d8e6b7f1a22", "startedAt": "2026-12-05T13:55:01.100Z",
               "lastProgressAt": "2026-12-05T13:57:30.915Z", "stalledLimitSeconds": 604800, "ceilingSeconds": 604800,
               "kind": "apply", "vm": "sql-prod-01", "live": true, "hasEntry": true } ],
  "truncated": { "entries": 0, "tombstones": 0 },
  "missing": []
}
```

* **Every entry** in `entries` is the journal entry of section 1.2 plus `detail` (`"full"` or `"summary"`), and for a
  summary, `stepCount`. Each full entry's steps carry `job` freshly read by `Get-JobById` through `CIM_ConcreteJob`
  (a job that cannot be found has `found:false`; the runner decides about it, `op_status` only reports).
* **`missing`** lists the IDs in `opIds` that have neither an entry nor a tombstone on the host (by name; an entry that
  cannot be read is not missing). It is never cut: an ID in it is absent even when `truncated` is not zero.
* **`bootTime`** is the host's `LastBootUpTime` now. The server compares it with the entry's own `bootTime` only to
  explain an interruption in the console; it never decides from it.
* **`runner`**: `armed` = the task and the folder exist; `folderOk` = owner and DACL are as the plan says;
  `filesOk` = the pinned files exist and their SHA-256 matches; `running` = a process holds
  `Global\EasyRMM-HyperV-Runner`; `reason` is null when everything is fine, else one of `not_armed`, `folder_acl`,
  `files_changed`, `task_disabled`, `all_signed` (machine policy AllSigned), `runner_dead` (armed and open entries
  exist but no runner process).
* **`holds[].live`** is computed by `Test-HostHold` by the **host's clock** (section 3.3). `hasEntry` is false when
  the key has no journal entry (a stale hold).
* **Trimming (64 KiB).** If the result is over 56 KiB the host drops, in this order, until it fits: tombstones
  (oldest first), summaries (oldest first), the `job` objects of ended entries. It **never** drops an open entry or
  a hold. `truncated` counts what it dropped. The server, seeing `truncated.entries > 0` or `.tombstones > 0`, asks
  again for the IDs it needs through `opIds`.

## 3. The hold

### 3.1 Value

```json
{ "startedAt": "2026-12-05T13:55:01.100Z", "lastProgressAt": "2026-12-05T13:57:30.915Z",
  "stalledLimitSeconds": 28800, "ceilingSeconds": 604800, "kind": "apply", "vm": "sql-prod-01" }
```

| Field | Type | Meaning |
|---|---|---|
| `startedAt` | time | Host clock. Written by the starting script, before anything else. |
| `lastProgressAt` | time | Host clock. Starts equal to `startedAt`. The runner raises it on progress (percent, BITS bytes or drain count changed; the same instant it sets the entry's `lastProgressAt`). |
| `stalledLimitSeconds` | int | No progress for this long and the hold lapses. From the organization's `hypervRebootHoldHours` (default 8, range 1 to 48), times 3600, given by the server in `_hold`. |
| `ceilingSeconds` | int | Hard ceiling from `startedAt`. **604800** (7 days). Given by the server in `_hold`. |
| `kind` | string | The entry's `kind`. |
| `vm` | string | The VM's name, for display. May be an empty string. |

Exactly these six keys. Readers ignore any extra. The `opId` is the key's name.

### 3.2 Where it is stored on the host

`HKLM:\SOFTWARE\EasyRMM\HyperV\Hold\<opId>`, value `hold` (REG_SZ JSON), written through `RegistryKey` with `Flush()`
under the journal mutex. **The starting script writes it first**, before the journal entry, so there is never an
entry without a hold. A hold is deleted by: the runner when the entry ends (`succeeded`, `failed`, `canceled`,
`rolled_back`); `op_close`; `hold_release`. A hold whose entry has ended is deleted at the next runner pass or, if the
runner is gone, ignored as not live.

### 3.3 Live, by the host's clock (`Test-HostHold`)

A hold is **live** when both are true, using only the host clock:

1. `now - startedAt < ceilingSeconds`
2. `now - lastProgressAt < stalledLimitSeconds`

A negative difference (the clock went backwards) counts as live. Scripts that check the hold (maintenance,
`restart-computer`, `restart-if-pending`, `shut-down-computer`, `restart-service`, EasyPatch `RestartHandler`) read
the `Hold` key only, never the journal, and exit 3 / defer while any hold is live.

**When an entry becomes `interrupted`, the runner rewrites its hold with `stalledLimitSeconds = ceilingSeconds`**
(and an unchanged `startedAt`, `lastProgressAt`): an interrupted operation holds until the ceiling, not until a
stall. See Decided in review 3.

### 3.4 The server's own hold (for comparison)

The server hold is a record property: `hold` (bool), `hold_started_at`, `last_progress_at` (server clock when it saw
progress), `hold_released_by`. Server rules are in plan §1b.4. The server never reads `holds[].startedAt`.

## 4. Injected server-only parameters

A parameter whose name starts with `_` is **server-only**. `winmod.Action` validation refuses a caller-sent one with
HTTP **422** `reserved_parameter`, for every action and every caller. The server adds them **after** validation
and **before signing**, so they are inside the signed parameters. A script reads them from `$p` like any parameter.
A script must treat a missing one as "not given" (see each row).

| Parameter | Set by | Injected into | Shape | Meaning, and what a script does when it is missing |
|---|---|---|---|---|
| `_reserved` | server `OperationGate`, from open records | every action that has `Action.Operation` set and writes to a volume (section 7.11 lists them) | `{"<volume>": <bytes>, ...}`: `volume` is the **lower-case drive letter** of the path (`"d"` for `D:\VMs\a.vhdx`; mount points and UNC paths are refused, so a letter names a volume; the Go side is `hvlib.ReserveOn`), bytes is the sum of `reserved` of every **other open record** for this device and that volume | The destination-space check (`Get-SpaceReserve`, through `Assert-SpaceReserve`) subtracts it: `free - reserved[drive letter] - ownSize >= reserveBytes` else `insufficient_space`. `{}` when none. A script that finds the key missing treats it as `{}` (never an error). |
| `_hold` | server `OperationGate`, from the organization's `hypervRebootHoldHours` | every action that has `Action.Operation` set (so every starting script) | `{"stalledLimitSeconds": 28800, "ceilingSeconds": 604800}` | The starting script writes the host hold with these two numbers and its own `startedAt`, `lastProgressAt`, `kind`, `vm`. **Missing means `{28800, 604800}`** (the defaults), never "no hold". |
| `_guardian`, `_guardianThumbprints`, `_guardianName` | server `OperationGate` (`checkTPMGrant`, ADR-0115 section 8.4), from the other host's `guardian_export_public` and `host_guardians` reads of the last ten minutes | `vm_tpm_grant_host` | `_guardian`: the other host's guardian metadata (public part), base64, at most 16,384 characters; `_guardianThumbprints`: `{"signing": "<hex>", "encryption": "<hex>"}`, upper case; `_guardianName`: `EasyRMM <host> <opId8>` | The guardian the grant adds. **Missing means refuse** (`invalid_params`): the server reads it on the other host, the console never sends it. The audit holds its length and SHA-256, never the text. |
| `_destination` | server `OperationGate` (`checkMove`, `checkMoveCheck`, ADR-0115 W3-3), from the destination's own `host_trust_status` of the last ten minutes | `vm_migrate_check`, `vm_migrate_receive`, `vm_migrate` | `"<computer>.<domain>"` as the destination reported it | The name A gives Hyper-V for B (the check and the send read it; the receive's job carries it for the audit). **Missing means refuse** (`invalid_params`): the server refuses `migration_state_unknown` before it sends without the read. |
| `_receive` | server `OperationGate` (`checkMove`, the send only), from the receive's record | `vm_migrate` | `{"folder": "<B's folder>", "switches": [{"adapterId": "<id>", "switchName": "<B's name>"}], "reservedBytes": <n>}` | What B made and reserved. The send refuses `switch_missing` for an adapter whose switch is not among B's names, `insufficient_space` when the VM's bytes exceed `reservedBytes`, and a folder other than `<path>\<vmName>`. **Missing means refuse** (`invalid_params`); the server refuses `receive_not_ready` while B has not recorded its folder. |
| `_requireEncryption` | server `OperationGate` (`checkMove`), from the organization's setting | `vm_migrate_receive`, `vm_migrate` | `true` or `false` | `true`: the host checks its own part of the encryption rule (SMB performance; on B, SMB encryption required) and refuses `unencrypted_migration_refused`. **Missing means `false`**: the server checks both hosts' reads before it sends, so the host check is a second net. |
| `_guardianName` (copy), `_receiveKey` | server `OperationGate` (`checkGuardianReceive`, `checkGuardianSend`, ADR-0115 section 8.5) | `guardian_receive` (`_guardianName`, `EasyRMM <source host> <opId8>`), `guardian_send` (`_receiveKey`) | `_receiveKey`: `{"modulus": "<base64, 384 bytes>", "exponent": "<base64>", "keyId": "<hex SHA-256 of the modulus>"}`, the public half of the receive's one-time key from its journal (an output of kind `key`) | The name B gives the copied guardian, and the key A encrypts the envelope to. **Missing means refuse** (`invalid_params`); the send also refuses a key that is not RSA 3072 or whose `keyId` is not its modulus's SHA-256. |
| `envelope` (a **job secret**, not a parameter) | server `OperationGate` (`checkGuardianImport`): A's newest `guardian_send` result for the receive, of the last ten minutes, checked against its length, SHA-256, key ID and thumbprints | `guardian_import` | the envelope, base64 (section 8.5 of ADR-0115) | Sealed apart (`winmod_job_secrets`), placed in the parameters at delivery only and deleted then; never in the job's stored parameters, its audit row or a browser. **Missing means refuse** (`invalid_params`). |
| `_registeredVmIds` | server `OperationGate` / preflight, from the latest `inventory` of every Hyper-V host in the organization (cluster nodes included, this host included) | `leftovers_list`, `leftovers_delete`, `vm_delete`, `vhd_delete`, `op_rollback` | `["<vmId>", ...]` lower-case GUIDs, sorted, no duplicates, at most 20,000 | Used by the leftovers rule: a file named by a GUID in the list is not a leftover. **Missing means refuse**: a deleting action with no `_registeredVmIds` refuses `command_failed` ("the server did not send the VM list"). Deleting nothing is always safe. |

* **`_registeredVmIds` and staleness.** The server computes staleness, not the script. For `leftovers_delete`,
  `vm_delete` with `deleteFiles`, `vhd_delete` and `op_rollback` that deletes, the server's preflight refuses
  `peer_inventory_stale` ("cannot be sure: <host> not read since <time>") **before** it sends, when any Hyper-V
  host's latest inventory is older than 24 hours or truncated. For `leftovers_list` it sends anyway and shows the same
  sentence next to the candidates on the console (a list is read only). The script never emits
  `peer_inventory_stale`.
* **Action parameters the console sends** that carry the operation: `opId` (UUID, required on every operation action,
  a new one after any refusal) and, on `op_resume`, `op_rollback`, `op_close`, `epoch`.
* **The record's size for a reservation** (`reserved`) is computed by the server from the request (disk size, export
  size estimate, copy size). The script's own size is `ownSize`, computed in the script, and subtracted from the
  free space as well as `_reserved`.

## 5. Refusal and result codes

"Emits" is who creates the code: **H** = a host script (a winmod result `error.code`), **S** = the server (HTTP error
or a record/run outcome, never sent by a script), **R** = the runner (written into the journal's `error.code`).
Codes in `hvlib` (common) are emitted by every H script that needs them.

### 5.1 Common refusals (every script, from `hvlib`) (H)

`module_missing` (Hyper-V module absent), `hyperv_not_running` (VMMS not running), `os_unsupported`, `not_found`,
`vm_renamed`, `clustered_vm` (the VM is a cluster role), `shielded_vm`, `vm_state`, `vm_must_be_off`, `vm_busy` (another
Hyper-V operation uses the object), `access_denied`, `insufficient_space` (below the free-space reserve, §5.7),
`command_failed` (Hyper-V's own message, display only), `path_refused` (path fails `Test-HostPath` or `Get-PathReason`),
`exists`, `not_supported`.

### 5.2 Operations table (§4) and §1b codes

| Code | Emits | Meaning |
|---|---|---|
| `stale_request` | H | Resume, Roll back or Close carried an `epoch` that is not the entry's current one. Nothing changed. |
| `already_started` | H | The journal entry for this `opId` already exists. The starting script changed nothing. **The server treats it as "delivered and started"**: the record is settled from the journal, not failed. |
| `operation_exists` | S | HTTP 409. The same `opId` already has a record. The body carries the record. No second job. |
| `runner_unavailable` | H | The runner cannot be armed or did not acknowledge within 15 s. The message gives the reason (`not_armed`, `folder_acl`, `files_changed`, `task_disabled`, `all_signed`, `no_ack`). **Nothing started**; the script removed its own never-acknowledged entry and hold first. The server settles the record `not_started` (the result says `notStarted:true`, section 7.1). |
| `runner_busy` | H | `runner_repair` refused: the runner process is running. |
| `not_interrupted` | H | `op_resume` / `op_rollback`: the entry is not `interrupted`. |
| `no_rollback` | H | `op_rollback`: no step from the safe state back has a `rollback`. |
| `not_closable` | H | `op_close`: the entry is open and progressing (section 7.7 gives the exact rule). |
| `no_hold` | H | `hold_release`: no host hold exists for the `opId`. |
| `job_finished` | H | `job_cancel`: the job had already ended before the call. |
| `not_cancellable` | H | `job_cancel`: the job's `Cancellable` is false. |
| `cancel_refused` | H | `job_cancel`: Hyper-V returned a refusal; its code and text are in the message. |
| `clustered_vm` | H | The job belongs to a clustered VM (also a common refusal). Use `cluster_move_cancel`. |
| `replica_job` | H | The job is a Replica job. |
| `merge_job` | H | The job is a merge, including a checkpoint delete's merge. |
| `not_allowed` | H | The job's type is not on the allow-list (export, storage-only migration, disk create, copy, convert, compact). |
| `clustered_host` | S (preflight), H | The host is a cluster node and the action is one wave 1 and 2 refuse there (§5.9). |
| `host_offline` | S | An involved agent is not online within 2 minutes. |
| `agent_too_old` | S | An involved agent is below `hyperv.MinAgentVersion`. |
| `easypatch_agent_too_old` | S | The EasyPatch agent lacks the capability `hyperv-hold` (constant `AgentHoldsForHyperV`). Tier 3 refused with this code. Tier 2 asks the extra confirm "The EasyPatch agent on this host will not wait for this operation." |
| `restart_pending` | S (preflight), H | A restart or shutdown is counting down: a run `sent`/`running` or succeeded in the last 10 minutes, `device_expected_offline` active, an EasyPatch `Restart` job active, or event 1074 since boot with no later abort (`Test-RestartPending`, H). |
| `vm_operation_open` | S | An open record exists on the same VM, or on the host for a host-wide operation. |
| `hyperv_operation_open` | S | HTTP 409. Retire or an organization move refused while a record is open on the device (`BlockersOf`). |
| `hyperv_hold` | S | HTTP 409. The console's EasyPatch restart was refused while a hold is live. |
| `peer_inventory_stale` | S | A Hyper-V host's inventory is older than 24 h or truncated, so deleting is refused (section 4). |
| `reserved_parameter` | S | HTTP 422. A caller sent a `_`-prefixed parameter. |
| `insufficient_space` | H | The destination's free space minus `_reserved` minus the operation's own size is under the reserve. |
| `switch_missing` | H | A named switch does not exist. |
| `vhd_busy` | H | The disk is in use by another operation. |
| `jobs_running` | H | `service_restart`: a VMMS job is running (EasyRMM's or not). |
| `import_disk_outside` | H/R | A disk or DVD of the planned VM is not inside the import folder (or the operation's copy), or is in use, or fails `Test-HostPath`. The planned VM was destroyed. |
| `staging_path` | H | A path has a `.easyrmm-partial-*` segment. (`vm_import`'s own code; `Get-PathReason` says `path_refused` for every other action.) |
| `csv_delete_refused` | H | A path is on a cluster shared volume or under any reparse point. Nothing is deleted. |
| `in_shared_folder` | H | The candidate is under the path of a non-special SMB share on this host. |
| `in_use_remote` | H | An SMB open file exists under the candidate. |
| `in_use` | H | A registered or planned VM, checkpoint or disk chain uses the candidate. |
| `vhd_is_parent` | H | The disk is the parent of another disk. |
| `unknown_files` | H | The folder holds an extension not on the allow-list. |
| `hash_mismatch`, `not_transferred` | H | `iso_download_finish` codes (§4). |
| `held` | S | Run outcome (not a script code): a restart, shutdown, service or software run was held. Its exit code is 3 on the host ("held by a Hyper-V operation; not run"). The run ends `failed` with that text and its owner is told. |
| `held_past_window` | S | A held scheduled run reached the end of its window and expired. Owner and the device's notification channel are told. |
| `host_restarted` | R | The runner found a later boot time than the entry's `bootTime`. Writes `interrupted`. |
| `runner_stopped` | R | The runner restarted and an open entry was between steps. |
| `job_vanished` | R | A running step's job cannot be found and was not seen to finish. `interrupted`, never `done`. |
| `journal_rolled_back` | R | The entry's `revision` is lower than a copy the runner holds in memory, or a step came back `pending` that was `starting`. `interrupted`, nothing started. |
| `canceled` | R | A step's job ended at `JobState` 8. |
| `pair_ended` | H | The error of a receive's `await` step that `op_pair_end` released (ADR-0115 section 1.2). The entry ends `failed`. |
| `vm_arrived` | H | `op_pair_end`: the VM (by the entry's `vmId`) is registered or planned on this host, so the receive is not released. |
| `not_waiting` | H, S | `op_pair_end`: the entry is not `running` or `interrupted` at an `await` step (the host), or the record is not an open receive of this host (the server). |
| `pair_mismatch` | S | A half of a pair does not match the record its `pairOpId` names: no such receive, another kind, another host, another send, another `vmId` or bound parameter; or a receive's `pairOpId` names a record that exists. |
| `receive_stale` | S | The receive a send names was created more than 60 minutes ago (`ReceiveMaxAge`). |
| `receive_not_ready` | S | The receive a send names is not `running` at its `await` step by a read of the last two minutes, or is being released. |
| `not_same_domain`, `migration_state_unknown`, `vm_session_open`, `replication_enabled`, `unencrypted_migration_refused` | S | ADR-0115 W3-3, a move's two halves: the hosts are in two domains; a read the rule needs (both hosts' `host_trust_status`, their `hyperv.status` when encryption is required) is missing or older than ten minutes; someone has the VM's console open through A; A's replica read shows the VM replicated; the organization refuses unencrypted traffic and the hosts are not set up for SMB with encryption. |
| `tpm_destination_cannot_open` | S | ADR-0115 section 8.3: the host a VM (or its replica) is about to start on cannot open its TPM, by the reads of both hosts. Callers: planned failover, the reverse's switch-over, and the W3-3 move, W3-7b unplanned failover and W3-8b cluster move through `hyperv.Service.RequireTPMOpenable`. |
| `replica_tpm_unprotected` | S | The same check for enabling Replica: the replica host could not open the replica's TPM. |
| `tpm_state_unknown` | S | The check has no read of the last ten minutes of the VM's TPM or of the destination's guardians, or a read it cannot decide on (a protector it could not read, a truncated guardian list). Refuses; the console keeps the reads fresh while its dialog is open. |
| `guardian_not_read` | S | `vm_tpm_grant_host`: no `guardian_export_public` or `host_guardians` read of the other host of the last ten minutes. |
| `guardian_mismatch` | H, S | The other host's guardian is not that host's own local guardian (the server), or its metadata does not match the thumbprints, is not a guardian's public part, or names a key this host holds (the host). |
| `tpm_owner_missing` | H | This host does not hold the keys of the guardian that owns the VM's TPM. |
| `guardian_unavailable`, `guardian_missing`, `tpm_off`, `protector_unreadable` | H | The guardian package's other refusals before anything is written: no Host Guardian client; no local guardian to export (no VM of the host ever had a TPM); the VM's TPM is off; its key protector could not be read. |
| `already_granted` | H | The other host's guardian is already in the VM's key protector. Nothing changed. |
| `protector_changed` | H | Roll back of `grant`: the VM ran since the grant, so Hyper-V gave its key protector new bytes. The old bytes would lock its TPM; nothing is changed and the entry stays `interrupted` for Close. |
| `guardian_not_exportable` | H, S | The guardian copy (ADR-0115 section 8.5): the source does not hold the guardian's private keys in a form it can export (a copied guardian never is). |
| `guardian_here` | H, S | `guardian_receive`: the receiving host holds the guardian's keys already. Nothing started (pre-journal). |
| `guardian_copy_open` | H, S | `guardian_receive`: another copy of the same guardian to the same host is open. Nothing started (pre-journal). |
| `envelope_missing` | S | `guardian_import`: no envelope from the source for this receive of the last ten minutes. |
| `copy_not_waiting` | H, S | `guardian_import`: the receive is not `running` at its `await` step (the host, under the journal mutex), or by the last read (the server). |
| `key_missing` | H | `guardian_import`: the receive's one-time key is gone. Nothing added. |
| `envelope_invalid` | H | `guardian_import`: not an envelope, made for another one-time key, or its MAC does not match (checked before anything is decrypted), or what it holds is not a guardian's certificates. Nothing added. |
| `guardian_not_imported` | H | `guardian_remove`: the guardian's name does not start `EasyRMM `; EasyRMM removes only the guardians it added. |
| `guardian_in_use` | H | `guardian_remove`: a registered VM's key protector names the guardian, a planned VM exists or a protector cannot be read (nobody can tell), or an open `tpm_grant` or `guardian_receive` entry uses it. |
| `move_started` | S | `op_pair_end` refused by the server: for a person, the send exists and did not settle `not_started`; for the server itself, the move is not judged *not moved*. |

### 5.3 Alert and note codes (server only)

`hyperv_operation_interrupted` (alert: critical when the VM runs nowhere, a warning otherwise), `hyperv_hold_expiring`
(one hour before a stalled hold lapses), `hyperv_hold_long` (total duration passed `hypervRebootHoldHours` while still
progressing), `held_past_window`, `held: confirm to run` (a run note: a held one-off run waits for **Run now** or
**Cancel**), `hyperv_move_unresolved` (ADR-0115: on both hosts of a move the server cannot place; critical when fresh reads show
the VM running on neither; its subject is the send's `opId`; a person resolves it).

## 6. States and transitions

### 6.1 The host entry (`state`)

| State | Open? | Meaning |
|---|---|---|
| `starting` | yes | Written by the starting script; `ackAt` is null. |
| `running` | yes | The runner acknowledged it and steps run (`direction` says forward or rollback). |
| `interrupted` | yes | Stopped for a reason (boot, runner stopped, job vanished, lost write, a step with `onFail:"interrupt"` failed or was canceled). The runner starts nothing. |
| `succeeded` | no | All steps `done`. |
| `failed` | no | A step with `onFail:"end"` failed. Only recorded leftovers remain. |
| `canceled` | no | A step with `onFail:"end"` was canceled (job `JobState` 8). |
| `rolled_back` | no | `op_rollback` finished. |
| `abandoned` | no | `op_close`. |

**Who may change it on the host** (all under the mutex, with revision + 1):

| From | To | By |
|---|---|---|
| (none) | `starting` | starting script (also writes the hold first) |
| `starting` | `running` | runner (sets `ackAt`) |
| `starting` | (entry deleted) | starting script, when no ack within 15 s and the runner is not running; it then returns `runner_unavailable` |
| `running` | `succeeded` / `failed` / `canceled` | runner |
| `running`, `starting` | `interrupted` | runner (boot, kill found on restart, vanished job, lost write, step failure with `onFail:"interrupt"`); the **runner never moves an entry out of `interrupted` by itself** |
| `interrupted` | `running` (`direction:"forward"`, `epoch`+1) | `op_resume` (it sets the state; the runner then continues) |
| `interrupted` | `running` (`direction:"rollback"`, `epoch`+1) | `op_rollback` |
| `running` with `direction:"rollback"` | `rolled_back` | runner, when the rollback steps are done |
| `running` with `direction:"rollback"` | `interrupted` | runner, when a rollback step fails (epoch unchanged; `direction` stays `rollback`) |
| `interrupted`, or `starting`/`running` with no progress for 30 minutes | `abandoned` (`epoch`+1) | `op_close` (otherwise `not_closable`) |
| any ended entry | tombstone, then deleted | runner pruning |

### 6.2 Step states

`pending` → `starting` (flushed; `startingAt` set) → `running` (flushed; `jobId` set) → `done`.
`starting` or `running` → `failed` (job ended with an error, or `canceled`) or `interrupted`.
`pending` → `skipped` (e.g. "turn off, only if running", when it was off).
`done` → `rolled_back` (a rollback routine ran).
An interrupted step goes back to `pending` only through `op_resume` (and a writing step first deletes its staged
output; `attempt` + 1). A step is `done` for a **writing** step only on `JobState` 7 and `ErrorCode` 0 **seen by the
runner**. A step whose job vanished is `interrupted`, never `done`.

### 6.3 Epoch

* A new entry has `epoch` 1. The server's record starts at 1 and copies the entry's `epoch` on every read.
* `op_resume`, `op_rollback`, `op_close` carry the record's `epoch`. The host, under the mutex, compares it with the
  entry's. Equal: do the work, set `epoch` + 1. Not equal: `stale_request`, no change. A duplicate request is
  therefore refused.
* The server never raises `epoch` itself.

### 6.4 The start handshake

1. Starting script (under the journal mutex): check `_hold`, check the checks (space, names), create the **hold**,
   create the **entry** (`starting`), release the mutex.
2. Arms the runner if needed (`runner_unavailable` if not possible), triggers the task.
3. Waits up to 15 s for `ackAt`. On timeout: takes the mutex, and if the runner process is not running, deletes its
   own never-acknowledged entry and hold and returns `runner_unavailable`. If the runner is running but slow, it
   returns success (the entry exists and the runner will see it).
4. Returns the start result (section 7.1).

### 6.5 The server's operation record (`hyperv_operations.state`)

| State | Open? | Meaning |
|---|---|---|
| `recorded` | yes | Inserted in the job's transaction. Not yet delivered. |
| `sent` | yes | The job run was delivered to the agent. |
| `running` | yes | The journal entry exists and is `starting` or `running` (either direction). |
| `interrupted` | yes | The entry is `interrupted`. Alert `hyperv_operation_interrupted`. |
| `adopted` | yes | Found in an `op_status` with no record; created from the journal. Stays `adopted` while the host entry is open (running or interrupted). Alert. |
| `unknown` | yes | A delivered run left no journal entry or tombstone, or the host has not been read for 6 hours. Alert. |
| `succeeded` | no | The entry is `succeeded` (or a tombstone says so). |
| `failed` | no | The entry is `failed`. |
| `canceled` | no | The entry is `canceled`. |
| `rolled_back` | no | The entry is `rolled_back`. |
| `not_started` | no | The run reached a final state **without starting** (section below). |
| `abandoned` | no | `op_close` (the plan's name; the word "closed" in the brief is the action). |

**Open** = `recorded`, `sent`, `running`, `interrupted`, `adopted`, `unknown`. The hold is held in every open state.

**Server transitions** (the server settles **only from the journal and the job read by ID**; a `Wait` expiry never
cancels anything):

| From | To | When | Side |
|---|---|---|---|
| (none) | `recorded` | the `OperationGate` inserts it in the creating transaction, after preflight; a failed step-up rolls it back | S |
| `recorded` | `not_started` | the run expired undelivered, or was canceled before it was sent | S |
| `recorded` | `sent` | the run is claimed and delivered | S |
| `sent` | `not_started` | the script refused **before its journal write** (result `error.code` in `runner_unavailable`, or any refusal that carries `notStarted:true`, section 7.1) | S |
| `recorded`, `sent` | `running` | the entry is seen with `state` `starting` or `running` | S |
| `sent` | `unknown` | the run reached a final state (completed, failed, timed out, redelivered) and `op_status` shows no entry and no tombstone for the `opId` | S |
| `sent`, `running`, `interrupted` | `unknown` | the host has not been read successfully for 6 hours | S |
| `unknown` | whatever the journal shows | the next successful read finds the entry (or a tombstone) | S |
| `running`, `sent`, `unknown` | `interrupted` | the entry is `interrupted` | S |
| `running`, `interrupted` | `succeeded`, `failed`, `canceled`, `rolled_back` | the entry (or tombstone) is that terminal state | S |
| `interrupted` | `running` | `op_resume` was accepted (entry `running`, `epoch` raised) | S |
| `interrupted` | `rolled_back` | `op_rollback` was accepted and the entry became `rolled_back` (in between, the record is `running`) | S |
| (none) | `adopted` | `op_status` has an entry with no record; the server audits "operation found on the host that the server did not know", holds the device, and opens the alert if the entry is not ended | S |
| `adopted` | `succeeded`, `failed`, `canceled`, `rolled_back` | the host entry ended (the record keeps `adopted=true` in `detail`) | S |
| `interrupted`, `unknown`, `adopted` | `abandoned` | `op_close` accepted, or the server closed alone because the host is offline or rebuilt; at the host's next contact the server sends `op_close` housekeeping for the entry | S |
| any open state | (stays) | the host is online and the entry is open and progressing: `op_close` is `not_closable` | H |

The **host** never writes a record state. The **server** never writes a journal entry or a hold, except through the
`op_*` and `hold_release` actions (the host performs them).

### 6.6 Step names per sequence

The steps file defines the list; these names are fixed so the server and the console can show them. `W` marks a
writing step, `A` an atomic one. `onFail` is `end` only where marked.

| `kind` | Steps, in order |
|---|---|
| `create` (fixed or copied disk) | `disk` (W, `end`), `promote` (A), `vm` (A; Notes marker `EasyRMM:creating:<opId>`), `clear_marker` (A), `start` (A, optional, skipped if not asked) |
| `apply` | `checkpoint` (A, `end`), `turn_off` (A, skipped when the VM is off), `apply` (A) |
| `import` | `define` (A, `end`), `check_disks`, `adapters`, `realize` (A) |
| `iso_finish` | `complete` (`end`), `hash` (a work task), `promote` (A) |
| `write` (one-step writing job) | `job` (W, `end`), `promote` (A) |
| `storage_move` | `move` (A) |
| `write`, action `vm_export_share` | `job` (W), `manifest` (a work task), `promote` (A); Roll back `delete_share_staged` deletes only inside the staging folder |
| `import_copy` | `copy` (W, a BITS job; Roll back `delete_copy`), `complete`, `verify` (a work task), `promote` (A), `define` (A; Roll back `destroy_planned`), `check_disks`, `adapters`, `realize` (A) |
| `job` (one-step non-writing job) | `job` (A, `end`); `checkpoint_create` adds a second step `name` (A) after it |
| `check` (`import_check`) | `define` (A, `end`), `validate`, `destroy` |
| `vm_delete` | `plan` (`end`), `remove_vm` (A), `remove_files` |
| `vm_remove_old_copy` (ADR-0115 section 6.2, W3-7b; inline, like `vm_delete`) | `plan` (the disks are written down as leftover candidates, never deleted), `remove_replication` (A), `remove_vm` (A) |
| `replica_failover_unplanned` (ADR-0115 section 6.2, W3-7b) | `fail_over` (a work task; rollback `replica_undo_failover`), `start` (A, skipped unless `startVm`; failed when the VM does not run three minutes after it was started) |
| `replica_reverse` (ADR-0117; `start_initial` from W3-7b) | `fail_over` (a work task, skipped unless `switchOver`), `reverse` (A), `start_initial` (A; skipped when the replication already runs, otherwise `Start-VMInitialReplication`), `start` (A, optional) |
| `tpm_grant` (ADR-0115 section 8.4) | `import_guardian` (A, `end`; skipped when a guardian with the other host's thumbprints is here), `grant` (A; rollback `restore_protector`), `start` (A, skipped unless `startVm`) |
| `guardian_receive` (ADR-0115 section 8.5) | `key` (A; one-time RSA 3072 key `EasyRMM-guardian-receive-<opId>` in the machine key store, not exportable, its public half an output of kind `key`; rollback `delete_key`), `await` (`await`): done when the guardian, by both thumbprints, is here with both private keys (`guardian_import`, a control, put it there), `forget_key` (A) deletes the key if the import did not. `op_pair_end` and `op_close` of the entry delete its one-time keys (`Remove-OpEntryKeys`). |
| a pair's receive (`migrate_receive` and the other receive kinds of ADR-0115) | the kind's own steps (a destination folder, a one-time key), then `await` (`await`, `end`): done when the VM, by ID, is registered on this host, not busy, its configuration root under the destination folder (`Test-VmRegisteredHere`, which reads `Msvm_ComputerSystem` and the realized settings, never `Get-VM`: the runner's long-lived process would see a stale object) |
| `migrate_receive` (ADR-0115 section 3, W3-3) | `folder` (A, `end`; rollback `remove_folder`, which removes it only if empty), `await` (`end`; progress is the bytes under the folder, and `alive` while a VM with this ID is here or planned keeps the hold live with no new bytes), `keep` (A; the folder output becomes `promoted`) |
| `migrate_send` (ADR-0115 section 3, W3-3) | `move` (A, `end`, job `vmms`; records `startState`; Resume attaches to the recorded job while it runs, is done when the VM left this host, finds a lost job by the VM and `startingAt`, else `move_not_resumable`), `note_folder` (A; writes the VM's old folder down as a leftover, only after the move) |

## 7. The ten `ops/` actions

Package `server/internal/winmod/hyperv/ops/`. All results use the envelope of section 0. Tier, permission, timeout,
wait and drops are in plan §4's operations table and are not repeated here. **Every change action takes `opId` and, for
`op_resume`, `op_rollback`, `op_close`, `epoch`.** The changes are all by ID, never by name.

### 7.1 The start result (every operation-starting action, in every package)

```json
{ "opId": "...", "jobId": "Microsoft:6D2A...|null", "state": "running", "revision": 3, "epoch": 1, "alreadyStarted": false }
```

A refusal that happens **before** the journal write carries `"notStarted": true` in the **message-free result
field**: because a refusal has no `data`, the script emits such a refusal as `{ok:false, error:{code, message}}` and
the server decides `not_started` from the code list: `runner_unavailable`, `insufficient_space`, `switch_missing`,
`vm_busy`, `vhd_busy`, `exists`, `path_refused`, `staging_path`, `vm_must_be_off`, `vm_state`, `not_found`,
`clustered_vm`, `access_denied`, `not_supported`, `module_missing`, `hyperv_not_running`, `os_unsupported`,
`jobs_running`, `import_disk_outside` **only when emitted by the starting script's own pre-check**. A refusal
emitted by a runner step comes through the journal, not a result. All other codes, or no result at all, give
`unknown` if the run was delivered.

### 7.2 `op_status`

Section 2. Parameters: `opIds?`. No `opId`, no `epoch`. Tier 0.

### 7.3 `runner_repair`

* **Parameters:** none (the `opId` of a repair is not needed; it is idempotent).
* **Does:** creates the protected folder (`D:PAI(A;OICI;FA;;;SY)(A;OICI;FA;;;BA)`, owner SYSTEM or Administrators),
  writes the pinned `hvrun-<sha8>.ps1` and steps files, registers the task `EasyRMM Hyper-V runner` (SYSTEM,
  triggers on demand and at start-up, `MultipleInstances IgnoreNew`, no time limit, inline check), and triggers it
  if open entries exist.
* **Result:** `{"armed": true, "folderOk": true, "filesOk": true, "taskPresent": true, "triggered": false, "hvrunSha": "..."}`.
* **Refuses:** `runner_busy` (the runner process is running), `runner_unavailable` (message gives the reason,
  including `all_signed`).

### 7.4 `job_cancel`

* **Parameters:** `jobId` (string, the job's `InstanceID`), `opId` (string, optional: the record that names the job),
  `epoch` (int, optional, required when `opId` is given).
* **Does:** reads the job with `Get-JobById` (through `CIM_ConcreteJob`); applies the refusals and the allow-list
  (always, whatever the tier; the server picks tier 2 or 3 from the record); needs `Cancellable`; calls
  `RequestStateChange(4)`; waits up to 30 s and re-reads the job. If `opId` is given and the job belongs to a
  sequence, the runner stops that sequence at the step's safe state: the step ends `failed` with
  `error.code:"canceled"`, and the entry becomes `canceled` (if `onFail:"end"`) or `interrupted`. The runner never
  cancels anything on its own.
* **Result:** `{"jobId": "...", "outcome": "canceled|finished_first|pending", "jobState": 8, "errorCode": 0}`.
  `canceled` = `JobState` 8 seen. `finished_first` = `JobState` 7 seen ("finished before the cancel took effect").
  `pending` = accepted but still running after 30 s (the watcher settles it later).
* **Refuses:** `job_finished`, `not_cancellable`, `cancel_refused` (Hyper-V's code and text), `clustered_vm`,
  `replica_job`, `merge_job`, `not_allowed`, `not_found`, `stale_request`.

### 7.5 `op_resume`

* **Parameters:** `opId`, `epoch`.
* **Does (under the mutex):** checks the entry is `interrupted`; checks `epoch`; sets `epoch` + 1,
  `state:"running"`, `direction:"forward"`; the first non-`done` step goes back to `pending` (a writing step first has
  its staged output deleted through `Remove-OwnFile`/`Remove-FileSafely`, never reusing a file it did not see finish;
  a BITS job that still exists is attached again), `attempt` + 1; arms and triggers the runner.
* **Result:** `{"opId": "...", "epoch": 2, "state": "running", "step": "apply"}`.
* **Refuses:** `not_interrupted`, `stale_request`, `runner_unavailable`, `not_found` (no entry).

### 7.6 `op_rollback`

* **Parameters:** `opId`, `epoch`. Receives `_registeredVmIds`.
* **Does:** checks `interrupted` and `epoch`; sets `epoch` + 1, `state:"running"`, `direction:"rollback"`; the runner
  runs each `done` or interrupted step's `rollback` in reverse **from the safe state**. It **never deletes** a "Before
  applying" checkpoint. File deletions go through `Remove-FileSafely`.
* **Result:** `{"opId": "...", "epoch": 2, "state": "running", "direction": "rollback"}`.
* **Refuses:** `not_interrupted`, `no_rollback`, `stale_request`, `runner_unavailable`, `peer_inventory_stale` (S).

### 7.7 `op_close`

* **Parameters:** `opId`, `epoch`, `housekeeping` (bool, default false; true when the server sends it on its own at
  contact with an offline-then-back or rebuilt host).
* **Does:** under the mutex: finds the entry. Closable if `state` is `interrupted`, or `starting`/`running` with no
  `lastProgressAt` change for 30 minutes. Sets `state:"abandoned"`, `endedAt`, `closedBy`, `epoch` + 1; deletes the
  hold. Changes no VM, file, job, task or staged output. If the entry does not exist (`housekeeping:true` only), it
  deletes the hold if any and returns `entry:"absent"`.
* **Result:** `{"opId": "...", "epoch": 4, "state": "abandoned", "entry": "closed|absent", "holdDeleted": true}`.
* **Refuses:** `not_closable`, `stale_request`, `not_found` (no entry and not housekeeping).

### 7.8 `hold_release`

* **Parameters:** `opId`, `device` (the computer's name: the subject of the typed confirm `hyperv.hold_release:<name>`).
* **Does:** deletes the host hold for the `opId` (under the mutex). Does not change the entry. The server clears its
  hold in the same transaction as the request is created.
* **Result:** `{"opId": "...", "released": true}`.
* **Refuses:** `no_hold`.

### 7.9 `leftovers_list`

* **Parameters:** none. Receives `_registeredVmIds`.
* **Does:** takes the `leftoverCandidate` outputs of ended and interrupted entries and tombstoned journal outputs
  that are still on disk, and keeps those that are leftovers by plan §1b.7: no registered or planned VM on this host
  uses anything at or under it (`Get-VmFileUse`), no file under it is named by a registered VM or checkpoint ID on
  this host or by an ID in `_registeredVmIds`, not under a non-special SMB share, no SMB open file under it, not on a
  cluster volume or under a reparse point.
* **Result:** `{"leftovers": [ {"opId": "...", "outputIndex": 2, "kind": "stagingFolder", "path": "D:\\VMs\\.easyrmm-partial-3f2a9c1e\\",
  "sizeBytes": 53687091200, "reason": "The copy was interrupted; the VM is not using this folder.", "deletable": true,
  "refusal": null }, ... ], "truncated": false}`. `refusal` is null, or one of `in_use`, `in_shared_folder`,
  `in_use_remote`, `csv_delete_refused`, `unknown_files`, `vhd_is_parent`; the item is then listed with
  `deletable:false` so the console shows why. At most 200 items.

### 7.10 `leftovers_delete`

* **Parameters:** `opId` (the id of this deleting action, a fresh UUID), `device` (the computer's name: the subject of the typed
  confirm `hyperv.leftovers_delete:<name>`), `items`: one text of `<opId of the operation that made it>:<outputIndex>` pairs,
  comma-separated (at most 50). Receives `_registeredVmIds`.
* **Does:** deletes file by file through `Remove-FileSafely` (extension allow-list `.vhd .vhdx .avhdx .iso`, and
  `.vmcx .vmrs .vmgs .vsv .bin` only when their GUID is no registered VM or checkpoint, here or in
  `_registeredVmIds`); re-reads `Get-VmFileUse` and the SMB checks right before each deletion; destroys recorded
  planned VMs; removes recorded BITS jobs; sets the outputs `gone`.
* **Result:** `{"deleted": [ {"opId","outputIndex","path"} ], "kept": [ {"opId","outputIndex","path","reason":"<code>"} ]}`.
* **Refuses (whole request):** `not_found`. **Per item** (in `kept[].reason`): `in_use`, `vhd_is_parent`,
  `unknown_files`, `csv_delete_refused`, `in_shared_folder`, `in_use_remote`. The server's preflight emits
  `peer_inventory_stale` for the whole request.

### 7.10a `op_pair_end` (ADR-0115 section 1.2)

* **Parameters:** `opId` (the receive's), `epoch`. Tier 1, `hyperv.manage`. The server's gate (a control, `pair_end`) lets it through
  only for an open receive of this host: from the server itself when the move is judged *not moved*, from a person while no send exists
  for the pair or the send settled `not_started`. It marks the record `pairEnding` in the request's transaction, so no send can bind
  to the receive any more, and audits `hyperv.operation_pair_end` on both hosts.
* **Does** (`Stop-OpPairAwait`, under the mutex): an entry that has ended is answered with its real state and its hold is deleted;
  otherwise the entry must be `running` or `interrupted` with an `await` step as its current step, and the VM must be neither registered
  nor planned here. The `await` step becomes `failed` with `pair_ended`, the entry `failed` (`endedAt`, epoch + 1), and the hold is
  deleted. Nothing is undone and nothing is deleted: what arrived stays a leftover candidate of the entry.
* **Result:** `{"opId", "epoch", "state": "failed", "entry": "released"|"ended", "holdDeleted"}`. The server reads the host again.
* **Refuses:** `not_found`, `stale_request`, `not_waiting`, `vm_arrived`.

### 7.11 Summary table

| # | Action | Parameters | Result `data` |
|---|---|---|---|
| 1 | `op_status` | `opIds?` | section 2.2 |
| 2 | `runner_repair` | none | armed, folderOk, filesOk, taskPresent, triggered, hvrunSha |
| 3 | `job_cancel` | `jobId`, `opId?`, `epoch?` | jobId, outcome, jobState, errorCode |
| 4 | `op_resume` | `opId`, `epoch` | opId, epoch, state, step |
| 5 | `op_rollback` | `opId`, `epoch`, `_registeredVmIds` | opId, epoch, state, direction |
| 6 | `op_close` | `opId`, `epoch`, `housekeeping?` | opId, epoch, state, entry, holdDeleted |
| 7 | `hold_release` | `opId` | opId, released |
| 8 | `leftovers_list` | `_registeredVmIds` | leftovers[], truncated |
| 9 | `leftovers_delete` | `opId`, `items[]`, `_registeredVmIds` | deleted[], kept[] |
| 10 | `op_pair_end` | `opId`, `epoch` | opId, epoch, state, entry, holdDeleted |

**Which actions get which injected parameters.**

* `_hold` and `_reserved` (and `opId` required): every action with `Action.Operation` set. These are: `vm_create`,
  `vm_delete`, `checkpoint_create`, `checkpoint_delete`, `checkpoint_apply`, `vhd_create`, `vhd_copy`, `vhd_convert`,
  `vhd_compact`, `vhd_expand`, `vhd_shrink`, `vhd_merge`, `vm_export`, `checkpoint_export`, `import_check`,
  `vm_import`, `vm_move_storage`, `iso_download`, `iso_download_finish`, `leftovers_delete`. (Wave 2 and 3 packages
  add theirs.) `_reserved` is `{}` for those that write nothing. Its keys are lower-case drive letters (section 4).
* The start body of these actions is `Start-HvOperation` (hvlib): it takes `opId` and `_hold`, writes the hold and then the entry, starts the
  runner and returns the start result of 7.1; the same `opId` again returns `alreadyStarted: true` and starts nothing.
* `_registeredVmIds`: `leftovers_list`, `leftovers_delete`, `vm_delete`, `vhd_delete`, `op_rollback`. Besides the inventories' VMs it
  lists the VM of every move, export, import and Replica record of the organization from the last 30 days, and every half of a pair
  (ADR-0115 section 1.5). `leftovers_delete` of an item whose operation is a half of a pair is refused `peer_inventory_stale` until
  both halves settled and both hosts' inventories were taken after that.
* `op_resume`, `op_rollback`, `op_close`, `hold_release`, `job_cancel`, `op_pair_end`, `runner_repair`, `op_status` do **not**
  create a record; they refer to an existing one. They carry no `_hold` or `_reserved`.

## Decided in review

Each is where the plan was open, split, or contradicted itself. The safer reading was taken.

1. **Journal storage is one JSON value (`entry`) per key**, not a value per field. The plan says "registry, `RegistryKey`,
   flush" but not the layout. One value makes a write all-or-nothing, so a crash cannot leave a half-updated entry.
2. **`done`, `closed`, `succeeded`, `abandoned`.** The brief's `done` is a **step** state; the record's state for a
   finished operation is the plan's `succeeded`. `closed` is the **action** (`op_close`); the resulting state is the
   plan's `abandoned`. No state named `closed` or `done` exists on a record.
3. **An interrupted operation holds until the ceiling, not until a stall.** The plan lets an operation with no
   progress lapse after `hypervRebootHoldHours`, and lists `interrupted` among the held states. An interrupted
   entry can never make progress, so the plan's two rules together would release a hold on a VM that may be left
   down, after 8 hours. The runner therefore sets `stalledLimitSeconds = ceilingSeconds` when an entry becomes
   `interrupted`. The server does the same for `interrupted`, `unknown` and `adopted`. `hold_release` and `op_close`
   remain the ways out.
4. **`op_close` is allowed on an open entry with no progress for 30 minutes**, not only on `interrupted` ones. The
   plan says `not_closable` ("open and progressing") without a number. 30 minutes is the plan's own progress window.
5. **`stale_request` instead of failing silently** for every `epoch` mismatch, including `op_close` housekeeping.
   The server reads `op_status` first and sends the entry's current epoch.
6. **`job_cancel` applies the refusals and the allow-list whatever the tier.** The plan puts the allow-list only on the
   tier-3 case. A record-named job is not made more cancellable than any other.
7. **A step failure ends the entry as `failed` only when the step says `onFail:"end"`**; the default is `interrupt`,
   so Resume and Roll back are offered. The plan gives the states but not the rule.
8. **A rollback in progress is `running` with `direction:"rollback"`**, not a new state, and a failed rollback step
   returns the entry to `interrupted`. This keeps the state set to the plan's.
9. **`_hold` is the server's way to give the host its limits.** The plan names `_hold` in the phase-0c brief but never
   defines it. The host cannot read the organization's setting, and a time computed by the server would be compared
   with the host's clock (plan §5b). So `_hold` carries only two durations; the host adds its own times. A missing
   `_hold` means the plan's defaults (8 h, 7 days), never "no hold".
10. **A missing `_registeredVmIds` makes a deleting action refuse.** The plan says it is injected; it does not say what
    a script does without it. Not deleting is always safe.
11. **`peer_inventory_stale` is emitted by the server only**, before sending. The script cannot judge another
    host's inventory age. For `leftovers_list` it is shown as a note.
12. **`vm_operation_open` is also used for host-wide operations.** The plan names the code for the VM and gives the
    host case without a code.
13. **`reserved_parameter` is the code of the 422** for a caller-sent `_` parameter. The plan says 422 only.
14. **`op_status` returns open entries in full and ended ones as summaries**, trims itself to stay under the 64 KiB
    result limit (never an open entry or a hold), and the server asks for specific IDs with `opIds`. The plan
    says "every journal entry" and does not mention the limit.
15. **Refusals that leave the journal untouched are `not_started`** by the code list in section 7.1, because a
    refusal result has no `data`. Anything else, with no journal entry, for a delivered run is `unknown`.
16. **The hold is written before the journal entry, and deleted with it** on a failed start, so there is never an
    entry without a hold, and a failed start leaves neither.
17. **`staging_path` stays `vm_import`'s own code**; every other action's check says `path_refused`.
18. **EasyPatch capability string** is `hyperv-hold` (constant `AgentHoldsForHyperV` on the server side, and the
    agent's `AgentCapabilities` constant). To verify in the host branch's first commit whether the engine passes
    capability strings through unchanged.
19. **Times are never compared across clocks**, including `closedBy.at` and `ackAt`: they are host times, shown with
    the host's name, and never used in a server decision.


## Integration amendments (int/hyperv, decided in review)

These replace what the sections above say where they differ.

1. **No list parameters.** The winmod framework has no list parameter type, and a job's parameters are scalars. `opIds` (op_status)
   and `items` (leftovers_delete) are one comma-separated text, validated by a pattern on the host action (GUIDs, or
   `<GUID>:<index>` pairs, at most 50). Neither value can hold a comma, a quote or a space, so there is nothing to escape. The
   console and the watcher send this form; limits: 1,850 and 2,100 characters.
2. **Typed confirms are the framework's `<action>:<subject>`**: `hyperv.op_close:<VM name>`, `hyperv.op_resume`, `hyperv.op_rollback`
   (subject `vmName`, which the console sets to the operation's kind when the record has no VM), and `hyperv.hold_release` and
   `hyperv.leftovers_delete` (subject `device`, the computer's name). `op_*` actions take `vmName`; `hold_release` and
   `leftovers_delete` take `device`.
3. **`_registeredVmIds` is one text of 8-character prefixes.** The server sends the first eight hex characters of every registered
   VM ID, lower case, sorted, de-duplicated and joined with no separator (for example `1111111122222222`), not an array of full
   IDs. The 16 KiB bound on a job's parameters (which agents enforce) holds about 1,600 of them; full IDs held about 400. The
   host keeps a file whose name starts with any listed prefix, so a collision (about one in 2^32 for each pair) can only keep a file
   that could have been deleted; it can never delete one that is registered. The host accepts the text, or an array of prefixes
   or full IDs, and refuses `invalid_params` for anything that is not hex. The server refuses `vm_list_too_large` (409,
   "Nothing was deleted") when the list and the request's own parameters do not fit; it never sends a shortened list. The old
   20,000-ID ceiling is gone.
4. **`operation_exists` (409)** carries `opId` and `state` in its fields; the console reads the record by ID and says the
   operation is already listed in Tasks.
5. **Steps files are `.psm1`** and the runner source is `ops/runner/_hvrun.ps1` (host notes, items 1 and 2).
6. **The volume key is the lower-case drive letter** (P0, wave 1): `_reserved` and the server's `reserved` column are keyed `"c"`, `"d"`, not by a volume GUID, which no script could produce without a path-to-volume lookup. `Get-SpaceReserve` returns `reservedBytes` as well. A library never reads `$p` (the AST check follows taint by variable name), so the body passes `(Get-Prop $p '_reserved')` as the third argument of `Assert-SpaceReserve` / `Get-SpaceReserve`, and `(Get-Text $p 'opId') (Get-Prop $p '_hold')` to `Start-HvOperation`. `vm_delete` is `Registered`, so the server sends it `_registeredVmIds`.
