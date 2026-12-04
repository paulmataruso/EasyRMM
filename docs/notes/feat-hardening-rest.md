# feat/hardening-rest (ADR-0051, ADR-0054)

## Built
- Devices list: choose devices, then *Check hardening on N devices*. A choice of Windows and Linux computers is sent as one job per platform (`BulkHardeningCheckDialog.tsx`). Other platforms and devices without an agent are listed as left out. Needs script.run.
- ADR-0051 amended (decided in review).

## Already built (verified by grep and tests, not rebuilt)
- Undo removes the keys apply created (`Get-ErMissingKeys`, `Remove-ErEmptyKeys` in windows.ps1; ADR-0054 "Undo removes keys apply created"; `windows_hardening_keys_test.go`). The "two empty policy keys" item is this fix.
- Harvest coverage and the two-step module state in the console: `harvestText` and the module row in `WindowsHardening.tsx`, tested in `windowsHardening.test.tsx`.
- Console Linux apply and undo: `HardeningChangeDialog.tsx`, tested in `hardeningChange.test.tsx` (passes).
- The VM test harness drives machines over a virtio-serial port (`internal/vmtest`, `runner.sh`, `harness.service`).

## Proven where
- Vitest only: `bulkHardeningCheck.test.tsx` (split by platform, both jobs posted), plus the existing hardening, devices and registryBulk suites. `tsc --noEmit` clean. No Go changed.
- No real computer used.

## Not done
- Apply and undo on a mixed selection: kept to one device at a time on purpose (step-up, typed name, guard).
