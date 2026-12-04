# feat/job-targets (P10: ADR-0064, ADR-0067)

## Built
- A scheduled script task keeps a selection (device group or tag) and resolves it again at every run, as the task's
  owner (`jobs.ResolveScriptSelection`; `schedule.Targets.Selection` and `Confirmed` in `target_query`, no new column).
  Creating or saving it refuses a number other than the one confirmed.
- The ADR-0064 guard on unattended runs: a run whose selection resolves to more devices than confirmed is held (state
  `skipped`, detail starts "Held (selection_changed)", no job, schedule kept). Saving the task with the new
  `confirmCount` releases it. A shrunk selection runs on what is left; an empty one makes no job.
- A new selection kind `tag` (organization id plus tag, from `device_tags`): the preview, the registry bulk change, the
  kept `job_selections` row, and tasks. Migration `97301_job_selection_tag.sql` (kind check, `tag` column, read policy
  so a site-level user sees tags of devices they see).
- Console: registry bulk dialog takes a typed tag ("Or the devices with a tag", per-device preview as before); the
  scheduled task form takes "Every device here" / a device group / a tag, with counts and the typed number, and says
  when a saved task is held.
- PowerShell 7 counts in the left-out counts: already built (the rule requires `job.pwsh`); now covered by a test.
- Per-device preview for the bulk change: already built (`devices` in the preview); works for tags.
- ADR-0064 (new "Targets again at each run, and by tag") and ADR-0067 line amended; "decided in review".

## Proven where
Integration tests against PostgreSQL: `jobs` (`TestSelectionByTagAndPwshCounts`, existing selection tests) and
`schedule` (`TestSelectionResolvedAtEachRun`: shrink, grow held, wrong and right confirmation, devices replace the
selection). vitest: `registryBulk.test.tsx` (by tag), `taskSelection.test.tsx`. No real computer used.

## Not done
- "Filter" selections beyond tag (e.g. a saved device filter): only tag was built; the device list has no stored filter.
- Patching-engine tags (EasyPatch) are a different store; not selectable.
- A workflow's run-script action stays one device (its event's); no selection there.
- Batches past 500 devices; the Run script dialog still picks tags only through the registry dialog (script run
  dialog takes group/site/organization as before).
- Held runs show in run history as skipped with the reason; no separate state or alert.
