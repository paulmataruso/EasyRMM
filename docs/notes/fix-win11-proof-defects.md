# fix/win11-proof-defects

Fixes for the defects a real-computer proof on Windows 11 found in 1.0.0-rc.15. No `easypatch/` change.

## What changed (for the changelog)
1. **Removal with a hold.** The hold's organization is checked before anything runs: an id that is not an EasyRMM
   organization (the patching engine's own id, or an unknown one) is 404 for everyone, an EasyRMM organization that
   is not in the engine is 409 `easypatch_not_linked`. The not-linked 409 was swallowed as "already held", which
   removed the update with no hold and no `patch.hold` audit row; it now stops the removal. Same 404 for the
   organization of a fleet scope. Other patching routes already take EasyRMM ids only (scope, policy, hold release).
2. **Registry owner reader.** Cause: the reader's `gpresult` (Group Policy preferences, advanced audit) takes about
   25 s on a domain member that has not asked its domain controller for a while (8 s warm); SID translation and the
   owner lookup are fast (the whole context is about 2.5 s without it). With the PowerShell start, the total passed
   the agent's 20 s timeout. Now the request carries `deadlineSeconds` (15); gpresult gets the time left, and where it
   does not finish the values are `cannot_tell` with reason `unreadable` and a note, in time. A warm run still answers
   fully.
3. **`GET /job-runs/{id}/result`** answers other kinds with a typed 409 `result_wrong_route` that names the route
   (`/eventlog` for event log runs, `/output` for scripts, software, hardening, maintenance and winmod) instead of 500.
   The check is in the shared reader, so registry export and undo are covered too.
4. **Device removal with agent.** MeshAgent's folder is removed before the Defender exclusions; with no usable record
   the fixed set's exclusion of a folder that is gone is now removed (it was skipped as "does not verify"). The empty
   `Program Files\EasyRMM\Agent` folder, and `Program Files\EasyRMM`, are queued for delete at restart after the exe
   (`host.RemoveFolderLater`). The hardening `lock` file is removed, and the Hardening and `ProgramData\EasyRMM`
   folders when that leaves them empty; the hardening manifest and `EasyPatch\logs\uninstall.log` stay.
5. **Install Chocolatey** (`win.software.chocolatey-install`): the library's one script that runs downloaded code,
   by Chocolatey's official install script from a fixed address, TLS 1.2, dry run, idempotent, check only when
   Chocolatey is there. ADR-0094 amended ("decided in review"), rule exception by key, catalogue regenerated (212).

## Proven where
- Tests that fail without the fix: `easypatch/removehold_integration_test.go` (verified failing before),
  `jobs/result_route_*_test.go` (per kind, plus an event log run on a database), `agent/defender` (gone folder),
  `agent/cmd/easyrmm-agent/removal_leftovers_test.go`, `agent/registry/owner_request_test.go`,
  `internal/winpolicy` (deadline wiring), `scriptlib/chocolatey_test.go`.
- Win11 VM 172.16.0.74 (read-only, own temp folder, deleted): profiled the reader (gpresult 25 s cold); ran the reader
  with an 8 s deadline (answered `cannot_tell`/`unreadable` with the note) and with 30 s (answered `none`);
  ran Install Chocolatey with `-WhatIf` (address answered HTTP 200, exit 0).

## Not done / not proven
- A real Chocolatey install (the sandbox denied it before); needs a person to run the manual case.
- `RemoveFolderLater` and the real self-uninstall were not run (no uninstall of the live agent): Windows-only code,
  checked by `GOOS=windows go vet` only. The reboot-time folder delete needs a run on a VM that is then restarted.
- A first registry prepare on a cold domain member still gets `cannot_tell` for owners (with the reason); the next
  one, with gpresult warm, answers. Making gpresult unnecessary for registry values is a larger change.
