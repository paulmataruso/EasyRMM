# feat/office-wizard (WP-O3)

Based on origin/main with feat/pkgsearch-ui (S3) and feat/office-core (O1) merged, in that order. The merge conflicts in `docs/security/threat-model.md` and `server/internal/app/app.go` were both "keep both sides".

## Built
- `web/src/pages/software/OfficeWizard.tsx`: `InstallOfficeButton` and the five-step wizard. `softwareOfficeText.ts`: choices, KMS validation, request builder.
- Buttons: device Software tab (Windows devices only), Jobs, Software page header.
- Tests: `officeWizard.test.tsx` (13): each step, EEA, KMS validation, refused computers, keyboard.

## Departures from the plan
1. **Own dialog, not `SoftwareDialog`.** The wizard is a separate dialog, not "Microsoft Office" in the manager list of `SoftwareDialog`; that file is untouched. It reuses Dialog, DevicePicker, TimeoutField and the wait list.
2. **One server endpoint added** (outside the O3 row): `POST /api/v1/jobs/software/office-check` (`jobs.CheckOfficeDevices`, route in `jobsapi.go`). Nothing in the contract gave the console a per-computer verdict before a job exists, and the job refuses all-or-nothing with one sentence. `officeSupported` now uses the same `officeVerdicts`. Its message for a computer with no inventory changed from "HQ-NEW has not reported..." to "HQ-NEW: It has not reported..."; the integration test string was updated, and that test was not run (no database here).
3. **No "Save these choices" or catalog entry**, and no Add-package source "Microsoft Office": the catalog side (`officeConfig`) is O4's.
4. **Five steps** as decided in review (the owner asked only for a version prompt and a KMS prompt; edition and version, languages, KMS, remove older and review were the review's split), not the plan's four. Computers are chosen in step 1.
5. Web type `OfficeDeviceVerdict` added to `types.ts`.
