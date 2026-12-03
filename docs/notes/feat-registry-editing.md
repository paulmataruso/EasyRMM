# Notes for feat/registry-editing (ADR-0067 slices 2 and 3: writes, backup, undo, import), for the integrator

## Changelog lines

- Registry editor, writes (ADR-0067 slice 2): the Registry tab creates keys, creates and changes values of every editable type
  (text, expandable text, list, DWORD, QWORD, binary), deletes values and keys, for holders of `registry.edit`. Each dialog reads
  what is there, names the computer, and sends the change with what the person saw; the agent refuses a change that is stale,
  backs up first, makes it, reads it back and reports before and after. Deleting a key keeps its subtree and permissions (up to
  1,000 keys / 512 KiB, no links) and refuses otherwise. A **Changes** card lists changes and undoes them from the backup
  (with "Undo anyway" when the data changed since). Protected keys (services, boot, Run, Winlogon, IFEO, Policies, CLSID, Defender,
  deleting near a root) need step-up and the computer's name typed, checked on the server and again on the computer; SAM, SECURITY
  and the agents' own keys are refused. One change at a time per computer (waits for another change or a hardening apply).
- Registry import (slice 3): **Import .reg** parses a version 5.00 file (UTF-16/UTF-8, 256 KiB, 2,000 operations, one hive) on the
  server, previews it, and makes it as one change that stops at the first failure; one `registry.import` record.
- Audit: `registry.change`, `registry.change_result` (before/after per item), `registry.import`, `registry.change_view`.

## What was proven, and where

- Real Windows 11 (the shared test VM, as the logged-in administrator, not as LocalSystem): the Windows test binary
  (`TestRegistryWritesAsSystem`, built with `GOOS=windows go test -c`) and the real `easyrmm-agent.exe builtin registry` built from this
  branch, driven with JSON input files, under a scratch key `HKLM\SOFTWARE\EasyRMMTest-feat-registry-editing`: created keys; set
  REG_SZ, REG_EXPAND_SZ, REG_DWORD, REG_QWORD, REG_BINARY, REG_MULTI_SZ, the default value and a masked name; changed a DWORD to a
  string with an expectation, and the same change again was refused as changed since; deleted a value and put it back from its
  backup; deleted a subtree and restored it with its values and the same permissions (SDDL equal); the `Run` key was refused without
  the flag, `SAM` and EasyRMM's own keys refused even with it; the scratch key's own deletion needed the flag. Checked independently
  with `reg query`. The scratch keys and the temporary folder were removed; the installed rc.12 agent was not touched.
- PostgreSQL integration tests (`-tags integration`): creation, permissions, capability gating, refusals, step-up and typed name,
  the signed input, result checking against the input, masking, rows and audit, undo and undo anyway, the change lock, the import.
- Go unit tests with an in-memory registry for every outcome (denied, stale, ghost values, restore, time budget, stop on error).
- Web: vitest for the form, dialogs, protected flow, Changes card, import.

## Not done, or different from the ADR

- Not built: bulk changes (slice 4, needs ADR-0064's targets), reveal, `registry.data_remove`, the owner/hardening warnings of a
  prepare (W1/W2 not in main), masked values in the masked store (so a change that overwrote or deleted a masked value cannot be undone),
  differences against the computer in the import's preview, `REG_NONE` (`hex(0)`) import, automatic rollback of a failed import
  (it stops; Undo reverts what was made).
- Rename of a key or value is not in the ADR ("not offered") and was not built.
- Not run: Playwright e2e (needs the shared e2e lock and server); the Windows runners as LocalSystem and ARM64; the browser against a
  real EasyRMM instance (the owner's host was not touched).
- The console tree has no right-click menu for the new actions (the Registry tree has none today); the buttons are on the key card
  and in each value row.

## For the integrator

- Migration `90601_registry_changes.sql` (table `registry_changes`, RLS read by scope, insert by the system); renumber. The ADR called
  for it in slice 2; `registry_masked_values` from 00072 is unchanged.
- `agentproto`: input version 2 (`RegistryWriteVersion`), capability `builtin.registry.v2` (the agent lists it in `agent/jobs/exec_windows.go`),
  new input fields `items`, `protectedConfirmed`, `undoes`, `stopOnError`, new result lines `prep`, `backup`, `outcome`.
- `server/internal/jobs/delivery.go` and `channel.go`: a new `oneRegistryChangeAtATime` clause beside the existing two.
- Docs: ADR-0067 status and "Slices 2 and 3 as built", the ADR index row, `docs/operations/registry-editor.md`.
