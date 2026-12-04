# feat/hardware-rest (P2, ADR-0065, ADR-0098)

Migration: `server/migrations/96501_hardware_diagnostic_items.sql` (renumber at integration).

## What changed (for the changelog)
- Linux NVMe drives: the self-test uses `nvme-cli` (`device-self-test`, `self-test-log`) when installed; `smartctl` otherwise.
- Disks read through `smartctl` now carry the self-test facts (`selfTest`, `selfTestHours`), so a failed test fails the disk as for other disks.
- Windows `chkdsk /scan` and the memory test result are read from the run's output and kept as hardware items (kind `diagnostic`): a volume with problems or bad sectors is failing; a memory test that found errors is failing and counts in the `hardware_errors` alert. The chkdsk script ends well when the scan finished.
- Hardware RAID controllers (StorCLI and PERCCLI, read-only `show` commands) are reported and judged: controller, virtual drives, physical drives (new kinds `raid_controller`, `raid_volume`, `raid_drive`); a failing volume or drive counts in `hardware_errors`. Without the tool, a disk behind a controller shows "install StorCLI or PERCCLI". New cards on the Hardware tab.
- USB and bridged disks: `smartctl` is now asked on Windows too (`/dev/pdN`), as on Linux.
- `raid_degraded` alert kind (migration 96502): one alert a device while RAID arrays (md), virtual drives or drives are failing; default policy on, critical. RAID items no longer feed `hardware_errors`.
- The memory test result is read by the agent from the System log (events 1201/1202) with every hardware reading, so the first one after the restart reports it.
- ADR-0098 (Accepted in review): Redfish reader design, decisions recorded, not built.

## Proven where
- Tests only: parsers on fixtures, judge tables, script with stand-in tools, vitest, integration tests (diskselftest, hardware, monitoring) on a throwaway Postgres.
- Read on a VM: the real `chkdsk C: /scan` output and the Event 26226 message on the Windows 11 test VM (172.16.0.74): clean volume only. The saved fixture is trimmed from it.
- NOT proven on a real computer: StorCLI/PERCCLI JSON (fixtures follow the makers' published output shape; no controller in the lab), `nvme-cli` self-test, `smartctl -l selftest` JSON (written from smartctl 7.x's documented fields), chkdsk output of a volume with problems, Memory Diagnostic events 1201/1202 (documentation, not read), `smartctl.exe` on Windows, the edited `windiag.ps1` (not run; the old one was).

## Not done, and why
- Redfish (ADR-0098): the agent client and parsers (`agent/redfish`, floor 85) and the server ingest (`RecordRedfish`, migration 96503) are built on DMTF mockup fixtures. NOT built: the `bmc` credential type, the per-site reader nomination and BMC list, the reader job, the console pages, storage/memory resources. Only tests on the mockup files and a TLS stand-in controller; no real BMC read.
- No dedicated probing of USB bridges beyond `smartctl`'s own database.
- Web gates: `tsc --noEmit` and the touched vitest files pass; the project has no prettier gate.
