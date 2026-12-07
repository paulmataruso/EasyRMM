# feat/office-catalog (WP-O4): Office in the software catalog and policies

Base: origin/main plus origin/feat/office-wizard (O3, which carries S3, S1, O1, O0).

## What it does
- **Migration `96400_software_office.sql`:** source `office`, column `office_config jsonb`, CHECK `office_config` set exactly when `source='office'`. The release integrator renumbers it.
- **Catalog:** `SourceOffice`; `EntryInput.Office` and `Entry.OfficeConfig`. The identifier is the name the operator gives (same name rules as a private package), so one product can be saved under several names. A saved choice is validated as an install with `Env.Unattended`: `closeApps` and `removeOld` other than none are refused on save, the licence must be accepted, the choice is stored normalized, without `savedFrom`.
- **Policies:** an Office entry maps to manager `office`. "Installed" means every product of the entry shows in the computer's program list (name contained, case-insensitive; subscription Visio and Project are listed as "Microsoft Visio -" and "Microsoft Project -"). Install, remove (uninstall) and update map to the Office actions. The job is made with `SoftwareInput.Unattended` and `savedFrom` set to the entry (so the organization check in `officeSavedFrom` applies).
- **Grouping:** `Software.Office` is a pointer, so ApplyPolicy groups devices by `groupKey` (action plus the JSON of the choice), not by the struct.
- **Scheduled steps (follow-up closed):** `SoftwareInput.Unattended` (never from JSON). The schedule runner sets it; a software step is checked with `Software.CheckUnattended` when saved, so an Office step with `closeApps` or `removeOld` is refused when the task is saved, and again when it runs.
- **Console:** Source "Microsoft Office" in Add package hands over to the wizard; Edit on an Office entry opens the same wizard prefilled; the wizard has a "Save these choices" step (optional when installing, the last step in the catalog). Rows show a read-only summary and an Office source filter. The step says closing apps and removing older Office are never saved.

## Departures from the plan
- **No retry engine exists to stop.** Policies are applied by hand, so "blocked, not retried" is a derived state, not a stored column: the device's latest finished run of that entry's Office job with exit 2 or 5, and no newer inventory (`device_inventory.received_at`). ApplyPolicy leaves such computers out and counts them (`blocked`); the device page shows status "Blocked" with a sentence. The run's output is not readable by the app role (ADR-0063), so the reason is the meaning of the exit code, not the script's line. A one-off job lifts nothing by itself; new inventory does.
- **Known-build check not applied on save:** the catalog service has no release feed; a pinned build that is not in the feed is refused when the job is made, not when the entry is saved.
- **Save step in the wizard** sits before the review (step 5 of 6), as an explicit step, not a checkbox on the activation step as the plan's UI text had it.
- **Remove policy** uninstalls the entry's products (an explicit operator action), it is not blocked by the unattended rule.
- Update policies pass the entry's products and pinned version through; the device script decides (O5 owns update behaviour).

## Not done
- Office detection by program name has not been proven on a real Windows computer.
- The `jobs`, `software` and `schedule` coverage floors were not re-measured by CI here.
