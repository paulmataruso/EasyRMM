# Notes for feat/registry-editing (ADR-0067 slices 2 and 3: writes, backup, undo, import, masked store, reveal), for the integrator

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
  server, previews it, and makes it as one change; one `registry.import` record. `hex(0)` (`REG_NONE`) is imported.
- The import's preview compares every operation with the computer (added, changed, deleted, unchanged), with the protected keys and
  the owner and hardening warnings; it shows the operations at once and the differences when the computer answers.
- A failed import puts back what it already made (the agent reverses its own items from its backups, last first, and says which
  could not be put back); the Changes card shows such items as rolled back.
- Masked values: the data of a masked value that a change overwrites or deletes is kept apart (migration 92701, the existing
  `registry_masked_values`), so the change can be undone (with step-up; the data goes back without being shown). **Reveal** shows a
  masked value after step-up and is recorded as `registry.reveal` (never the data). **Remove data** on the Changes card removes a
  change's input, results and masked values at once, by someone other than the change's author (`registry.data_remove`).
- The edit dialog warns when Group Policy (or another owner) sets the value and will set it back, when the owner cannot be told, and
  when Windows hardening's record lists the value. They arrive after the form opens (the ownership reader takes seconds).
- The Registry tree has a right-click menu (also Menu key / Shift+F10) with the same actions as the dialogs, for a key and for a value row.
- Audit: `registry.change`, `registry.change_result` (before/after per item), `registry.import`, `registry.change_view`,
  `registry.reveal`, `registry.data_remove`.

## Added in the continuation (2026-12-03)

- Security: the secret typed for a masked value is no longer kept in the change's input. At creation it moves into `registry_masked_values` behind a
  `dataRef` (migration `93301_registry_masked_put.sql`: `easyrmm_registry_masked_put`, callable only for a change created in the same transaction); the
  delivery expands it into the signed payload only. Proven by `TestMaskedSecretTypedForAChangeIsNeverKeptInClear` (PostgreSQL): the stored input, every
  table but the store, API answers (job, result, changes list) and the log hold no trace; the function refuses a committed change.
- Changelog line: Bulk registry changes (ADR-0067 slice 4, API only): one change on 2 to 500 named devices with step-up and the count typed, one record per
  organization, one change row per device; **Undo on all** makes an undo per device.
- Proven in PostgreSQL integration tests only (`TestRegistryBulkChange`); not on a real computer (the Win11 VM is gone), not in the browser.
- Renumber `93301_` at integration.

## Added in the second continuation (2026-12-03): targets, bulk change in the console, bulk import

- Changelog line: Job targets chosen by organization, site or device group (ADR-0064): the job's transaction resolves the selection into the devices the
  caller can see and the job can run on, leaves the others out and counts them by reason (no permission by site, outside the script's level, no agent, another
  platform, an agent too old or silent, Quick Assist, development scope), and refuses a job whose typed number is not the number that will run
  (`selection_changed`, with the new counts). `POST /api/v1/job-targets/preview` gives the counts before running; the selection is kept with the job
  (`job_selections`, shown on its page). Library scripts (`JobInput.selection`) and the registry bulk change use the same path.
- Changelog line: The registry bulk change and **Undo on all** are in the console: the **Change on many devices** dialog from the Registry tab, the Devices
  list (chosen devices) and the tree's right-click menu on an organization, site or group (**Change registry**); counts first, step-up, the number typed.
  **Undo on all** is on the job's page and after the dialog starts (step-up, the number typed, "undo anyway").
- Changelog line: **Bulk import** of a .reg file on the same targets (`file` in place of `items`): read once by the server, stops at the first failure on each
  device and puts back what it made, one `registry.import` record per organization.
- Undo on all now needs `confirmCount` (the number of devices of the job).
- `create` in `server/internal/jobs/jobs.go` no longer takes the device ids; it tells the hub about the devices the job resolved to.
- Migration `94601_job_selections.sql` (renumber at integration).
- Proven in PostgreSQL integration tests: `TestJobTargetsBySelection`, `TestScriptJobBySelection`, `TestBulkImportBySelection`, `TestRegistryBulkChange` (jobs
  package), `TestJobTargetsAPI` (HTTP doors). Console: vitest `registryBulk.test.tsx` (dialog on a site, wrong number, selection changed, devices list, tree
  menu, .reg file, job page, permissions). Not on a real computer, and the Playwright spec was not run (the machine is loaded; the e2e lock and server
  were not taken).
- Not done: the console's Run script dialog still picks devices one by one (the API takes a selection for scripts); no per-device preview of a bulk
  change; the targets are resolved when the job is made, not at every run (F3).

## What was proven, and where

- Real Windows 11 (the shared test VM, 2026-12-03), a temp-folder build of this branch (never the installed agent, which kept running;
  everything removed afterwards: folder, scheduled task, scratch keys), under random scratch keys `HKLM\SOFTWARE\EasyRMMTest-*`:
  - **As LocalSystem through a scheduled task** (the real `easyrmm-agent.exe builtin registry`, driven with JSON input files, and the
    Windows test binary): created keys and values of every type and REG_NONE (read back with .NET and `reg.exe`); a plain read of a
    masked value shows no data and `reveal` sends it once; a masked value's backup carries its data; an import with a failing item (a key
    at the hive's root, which Windows refuses) was rolled back, last first, restoring a changed DWORD, a masked string, a deleted value,
    a REG_NONE value and removing the keys it made; deleting a protected key and restoring it from the backup, masked value included;
    a preview of 7 items gave added/changed/deleted/unchanged/refused and the protected flag; the real ownership reader (Windows PowerShell
    5.1 as LocalSystem) answered a prepare and a preview. Tests: `TestFailedImportPutsBackWhatItMadeAsSystem`,
    `TestMaskedKeyDeleteAndRestoreFromTheBackupAsSystem`, `TestRevealAndRegNoneAsSystem`, `TestPreviewAndPrepareWarningsAsSystem`,
    `TestRegistryImportItemsAsSystem`, `TestRegistryWritesAsSystem` all pass as LocalSystem; the first four also as the logged-in administrator.
  - Timing: the ownership reader takes 16 to 18 seconds on that VM (a prepare or a preview with it). The edit dialog therefore asks for the
    prepare without warnings first (`skipWarnings`) and for the warnings in a second read while the form is open.
- PostgreSQL integration tests (`-tags integration`, `server/internal/jobs`): creation, permissions, capability gating, refusals, step-up and
  typed name, the signed input, result checking, masking, the masked store (backups moved in, nothing in results, inputs or records), undo of
  a masked value with step-up and the delivery that expands the reference, reveal (asker only, step-up, recorded, no data in records), removal of a
  change's data (not by the author, undo gone, masked data gone), rollback lines stored as `rolled_back` and skipped by an undo, the import preview's
  comparison (hashes, never data; a line for no item is not kept; an old agent gets a note), the change lock, the import.
- Go unit tests (in-memory registry) for every outcome, the rollback (also when a rollback cannot be made), masked backups, reveal, REG_NONE,
  the preview, the prepare's warnings with a fake reader and the manifest, `InverseItem`.
- Web (vitest): the form, dialogs, protected flow, Changes card, import and its differences and rollback summary, reveal, data removal, the warnings,
  the right-click menus.

## Not done, or different from the ADR

- (Built later, see the second continuation above: ADR-0064's targets, bulk import and the console.)
- A masked value cannot be set in a bulk change (one input, many devices).
- An owner found by the reader on a real Group Policy computer was not seen: the VM has no policy for the values asked, so the real reader
  answered *none*. *Owner* and *cannot tell* are proven with a fake reader and in the console only. The hardening manifest was not on the VM
  (no hardening applied), so *Windows hardening set this* is proven with the manifest's JSON in tests, not on a computer.
- Not run: Playwright e2e (needs the shared e2e lock and server); ARM64; the browser against a real EasyRMM instance (the owner's host was not touched).
- Rename of a key or value is not in the ADR ("not offered") and was not built.
- A reveal of a value over 1 MiB is refused.

## For the integrator

- Migrations: `90601_registry_changes.sql` (earlier) and `92701_registry_masked_store.sql` (three functions: `easyrmm_registry_masked_data`,
  `easyrmm_registry_reveal`, `easyrmm_registry_data_remove`; each answers only under the system scope). Renumber both. `registry_masked_values` is from 00072.
- `agentproto`: input version 2 (`RegistryWriteVersion`), capability `builtin.registry.v2`. New ops `reveal` and `preview` (version 2, so an agent
  without v2 is sent none), input fields `items`, `protectedConfirmed`, `undoes`, `stopOnError`, `preview`, `skipWarnings`, item field `dataRef`, tree
  value field `ref`; result lines `prep` (now with `owner` and `hardening`), `backup` (now with the data of a masked value, replaced by `ref` on the server),
  `outcome`, `rollback`, `diff`. `agentproto.InverseItem` is the one place an item is reversed (server undo and the agent's rollback).
- `server/internal/jobs`: `registry_masked.go` (store, reveal, removal, expansion at delivery in `deliveryInputs`), `createQuery` is shared by reads, prepares,
  reveals and the import's comparison; `spec.sizeInput` bounds the signed size of an undo whose input holds references.
- API: `POST /api/v1/registry/masked/{id}/reveal`, `POST /api/v1/jobs/{id}/registry/remove-data`; the preview answers `diffRunId` and `diffNote`; a change row
  has `dataKept`.
- The agent's prepare starts Windows PowerShell as a child for the owner reader (`agent/registry/owner_windows.go`, a folder of its own, 20 s) and reads
  `%ProgramData%\EasyRMM\Hardening\manifest.json`.
- Docs: ADR-0067 status, "Slices 2 and 3 as built" and "What slices 2 and 3 left, built", the ADR index row, `docs/operations/registry-editor.md`.
- Console: `web/src/pages/devices/registry/` (`RevealDialog`, `PrepWarnings`, the menus in `RegistryTab`); `RegistryPanel` takes `canReveal` and `canRemoveData`.
