# feat/hostrun (package HR)

Hyper-V's host-side runner pieces, moved into one shared package, `server/internal/winmod/hostrun`, plus the Windows
keep-or-revert built on them. Base: `origin/int/hyperv` at a0e6c1e6. Plan: `OWNER1205_PLAN.md` section 2.3 and package 10.

## What was built

* `hostrun/src/lib.txt`: the journal, mutex, folder, file and task helpers, each taking a **root** (`HyperV`, `Change`, `CA`).
  Cut from `hvlib/src/lib.txt`: the registry and mutex block, the runner folder, file, command and task block, `Remove-OwnFile`,
  `Remove-OpRegistry`, and the small time and property helpers they use (`Get-Prop`, `Get-NowText`, `ConvertTo-UtcTime`, ...).
  `Register-HostRunTask` takes a list of triggers (Hyper-V passes the start-up trigger as before).
* `hvlib/src/lib.txt` keeps **one-line wrappers under today's names** (`Open-OpKey`, `Lock-OpJournal`, `Get-RunnerFolder`,
  `Register-OpTask`, ...). Hyper-V's paths, mutex names, task name, SDDLs, refusal texts and the `HvRunSha` variable are unchanged
  (`TestHyperVNamesAreUnchanged`). Every Hyper-V script and pin changed (more text in each script); behaviour did not.
* `hostrun/prefix.py`: the `fn_` renamer, moved out of `hyperv/gen.sh`, byte-identical output. `hyperv/gen.sh` calls it and
  puts `../hostrun/src/lib.txt` in front of `hvlib/src/lib.txt`. **For FW0's `winmod/firewall/gen.sh`:** run
  `python3 -I ../hostrun/prefix.py` over `cat ../hostrun/src/lib.txt ../hostrun/src/change.txt` and put the result after your
  head. The includer must define `Stop-With`; nothing else is needed (`Get-Prop` and the time helpers are in `lib.txt`, so drop
  duplicates of them from the firewall's own lib).
* `hostrun/src/change.txt`: keep-or-revert, one open change per computer.
  * Record `HKLM:\SOFTWARE\EasyRMM\Change\Ops\<opId>`, value `entry` (journal v1 envelope plus a `revert` object); value
    `current` on the root key names the open change; all writes under `Global\EasyRMM-Change` with `Flush()`.
  * `Install-ChangeRevert` (arm): refuses AllSigned policy, a runner whose SHA-256 differs, a foreign folder, a second change
    (`revert_pending`, reason is the open opId). Writes the pinned runner `<module>-revert-<sha8>.ps1` into
    `%ProgramFiles%\EasyRMM\Change` (protected DACL), saves the record, registers the SYSTEM task
    `EasyRMM change revert <opId8>` (inline owner/DACL/SHA check, exit 9), runs it once as a **dry run** that must record
    `probedAt` within 30 s (and calls the module's `Test-ChangeProbe`), then marks `armed` and starts the task again as the
    **watch**. If the dry run fails everything is removed and the answer is `revert_unavailable / probe_failed`.
  * The task has three triggers: start-up; once at +1 min repeating every minute for window + 15 min; once at deadline + 1 min
    (`StartWhenAvailable`). The watch is the same runner staying alive, looking every 5 s.
  * Due rule: forced (Revert now), UTC deadline passed, or monotonic time since arming (`Environment.TickCount`, same boot)
    at least the window. The restore waits up to 5 min for the module's services (`MpsSvc`, `BFE` for the firewall), sets
    `reverting`, calls the module's `Restore-ChangeState` (which must read back), then `reverted` or `revert_failed`.
  * `Invoke-ChangeKeep` (only while armed and not due; sets `kept`, removes the task and file, runs the persist block under the
    lock, clears `current`; `already_reverted`, `reverting`, `revert_failed`, `revert_due`, `unknown` otherwise),
    `Invoke-ChangeRevertNow` (marks and starts the task, so the revert does not depend on the caller), `Get-ChangeStatus`
    (a read: state `armed|kept|reverting|reverted|revert_failed|unknown`, deadline, result, task facts). States match what
    CH's `changes.Settle` takes (`HostArmed`... `HostRevertFailed`); `arming` shows as `unknown`.
  * `Test-ChangeBusy`: self-contained, no lock; `armed`, `reverting`, or `arming` for under 2 minutes. A record it cannot read
    counts as busy. A byte-for-byte copy is in `hardening/windows.ps1`, which now refuses apply and undo with
    `revert_pending: ...` (a Go test compares the copies; the CI script runs both on every state).
* `removal_hyperv*.go`: the uninstall rule is per root. `Change` is kept while any record is `arming`, `armed` or `reverting`
  (the task still reverts with the agent gone), `CA` while a restore is `starting`, `running` or `interrupted`; otherwise
  tasks, folder and key are removed. `removeHostRun()` is called from `removeLeftovers` (one line in `removal_leftovers.go`).
* `scripts/ci/test-hostrun.ps1` (new step in `backend-tests.yml`): real Task Scheduler as SYSTEM, with
  `hostrun/testdata/test-revert.txt` (built by `hostrun/gen.sh`, checked by a Go test) as the module under test.
* CI scripts adjusted for the move: `harness.ps1` (`Use-HvLib` loads hostrun's lib first), `test-hyperv-runner.ps1` (case 10
  builds its `lib.ps1` from both), `WinmodCommands.ps1` (the runner text's own functions include hostrun's).

## Proven where

* Go: `go test ./server/internal/winmod/... ./agent/cmd/easyrmm-agent/` (names unchanged, every called helper defined,
  deletes confined to `Remove-HostRunFile`, hardening copy identical, `gen.sh --check` of both gen.sh, prefix golden, removal
  rule per root). All PowerShell parses under pwsh 7.5 (Linux container).
* Windows CI: see the results at the end of this file.
* Not proven on a real machine: a real restart inside the window and a power-off across the deadline (the start-up and
  `StartWhenAvailable` triggers); an agent killed mid-change (the task does not depend on it, and the CI cases do not start
  an agent). The firewall's own restore (`MpsSvc`/`BFE` wait) is FW3W's.

## Decided in review

* Two files, not one: `lib.txt` (what Hyper-V and any runner needs) and `change.txt` (keep-or-revert), so Hyper-V scripts do
  not carry the change code.
* `Environment.TickCount` (32-bit, handled across the wrap) instead of `TickCount64`: Windows PowerShell 5.1 has no
  `TickCount64`. A restart is detected by the boot time moving more than 60 minutes (the boot time itself moves with the clock).
* The watch: a clock set back would also push the scheduler's trigger times back, so the minute triggers alone cannot honour the
  monotonic rule. The task is therefore started once armed and stays running, looking every 5 s; the triggers cover a killed
  watch, a restart and a missed time.
* A keep that arrives after the deadline answers `revert_due` and starts the task, instead of accepting a late keep.
* `Test-ChangeBusy` treats an unreadable record as busy.
* No coverage floor for `winmod/hostrun`: the Go package has no statements (the logic is PowerShell, tested in CI).
* No migration.

## Not done

* The firewall and CA runners (FW3W, FW1b, C1) are theirs; the library gives them `Restore-ChangeState` / `Test-ChangeProbe`
  as the interface. Hyper-V WP-X's switch revert should use root `Change` the same way.
* Hyper-V's own journal pieces stay in hvlib (holds, entries, tombstones, steps): they are Hyper-V's schema.

## Windows CI results (backend-tests.yml on feat/hostrun)

* Run 47610283323 (merge head with int/hyperv at dd35d2c8): green for the Hyper-V helpers (stand-ins and real, 5.1 and 7), the
  harness self-test (also 3x), the Hyper-V runner proofs 1-15, the hostrun cases (all 15), the AST check, both command checks
  and the Hyper-V tools test; Format, vet, lint green. The one red step is "State check against a standard user ..." in the
  agent job; the same step failed on `feat/hyperv-safety-host` run 47587681326 and has nothing to do with this branch.
* Earlier runs showed two things now fixed or seen once: a repeated opId answered `revert_pending` instead of `already_started`
  (fixed: the record is looked up first), and a hostrun wait that used the wall clock while a case set it back (now a
  stopwatch). The PowerShell 7 harness self-test failed once ("real Hyper-V types are loaded in this process", three mutants);
  it passed on the next three runs, so it is an environment flake.

## Follow-up (coordinator's review)

* **Monotonic clock:** `Environment.TickCount` (Int32: negative after 24.9 days, wraps after 49.7) is gone. The record has
  `tickAtArm` (an Int64 `Stopwatch.GetTimestamp()`) and `tickFrequency`; elapsed time is `(now - tickAtArm) * 1000 / frequency`.
  Case "the monotonic clock is a 64-bit count" fakes timestamps at the Int32 and UInt32 limits. A Go test forbids `TickCount`.
  Nothing in hvlib or int/hyperv uses `TickCount` (only EasyPatch's C#, which uses `TickCount64`).
* **The watch ends with the task:** `Remove-ChangeTask` stops the running instance first (keep, an arm that did not finish);
  the watch ends by itself when the record is over, and does not stop itself when it removes its own task. The agent's uninstall
  and removal (`windowsHostRun.Remove`) now run `schtasks /End` before `/Delete`. CI cases: after keep, after revert at the
  deadline, after revert now, after `revert_failed`, after a refused dry run, and a Go test for `Remove`.
* **"State check against a standard user" was red because of this branch's own test:** `test-hostrun.ps1` left the empty
  `%ProgramFiles%\EasyRMM` it had created, and those agent tests need a machine without it. Fixed in `Reset-Change`. (On
  `feat/hyperv-safety-host` the same symptom came from Hyper-V's `Remove-OwnFile`, fixed upstream in 9706ca9e.)
