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
- Not done: the targets are resolved when the job is made, not at every run (F3).

## Added in the third continuation (2026-12-03): Run script on a target, per-device preview

- Changelog line: **Run script…** is in the tree's right-click menu on an organization, a site and a group (for holders of `script.run`): the Run script
  dialog then runs one script on every device of that node that can run it. It shows the counts and why devices are left out, and asks for the number typed
  (`JobInput.selection` + `confirmCount`; a changed selection answers `selection_changed` and the dialog counts again).
- Changelog line: both dialogs (Run script and **Change on many devices**) list the devices one by one: those left out first with the reason, then those
  that will run it. `POST /api/v1/job-targets/preview` returns `devices` (id, name, site, willRun, reason, why), up to 1,000; the counts above include the rest.
- One component for both dialogs: `web/src/components/JobTargets.tsx` (`useTargetPreview`, `TargetPicker`, `TypedCount`); the type and the preview call moved
  there from `registry/runQuery.ts`.
- Proven: PostgreSQL integration `TestJobTargetsAPI` (devices in name order, with reason and why); vitest `registryBulk.test.tsx` (device list; the tree menu's
  Run script on a site: the scripts you may run, counts, wrong number refused, POST /jobs with selection and count; not offered without `script.run`).
  Playwright spec `web/e2e/targets-ui.spec.ts` written; see the report for whether it ran.
- Not done: the script page's own device picker still picks devices one by one (the tree is the way to a whole site); a group or site cannot be chosen
  inside the dialog, only from the tree.
