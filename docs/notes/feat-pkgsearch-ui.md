# feat/pkgsearch-ui (ADR-0106 WP-S3)

`AsyncCombobox` (generic) and `PackageIdPicker` replace the plain Package ID field in the catalog entry dialog, the
software dialog and the scheduled-task software step.

## Departures from the plan
- The software policy editor's "Package" is a select of catalog entries, not a typed ID, so it is unchanged.
- "Search on a computer" (apt, dnf, winget) reuses `DevicePicker` as a checklist and takes the one newly ticked computer. The
  choice is kept in the component, not in `useUrlState`, and is dropped when the source changes. Without a chosen computer,
  the server auto-chooses (S2); until S2 lands S1's 422 sentence is shown.
- The software dialog sends its own computer as `deviceId` for apt, dnf and winget. "System package manager" is apt, or dnf when
  the computer's OS description names a Red Hat family distribution; with no computer (catalog, scheduled tasks) it is apt.
- The suggestion list is inline under the field (no floating popup), so a dialog never clips it.
- The "no plain Package ID TextField" test is a source scan in `PackageIdPicker.test.tsx`.
- No eslint config exists in the repo; the checks run are tsc, vitest and the Impeccable detector (the frontend CI steps).
