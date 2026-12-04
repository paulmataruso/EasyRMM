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
- ADR-0098 (Accepted in review): Redfish management controller reader (BMC), built (storage and memory resources excepted):
  - Credential kind `bmc` (migration 96504, renumber at integration): sealed in the keystore like the others; `keystore.ReadForReader` opens it for the system caller only, audited per opening; a controller's credential cannot be deleted while it is used.
  - A site's BMC reader nomination and BMC list (96504: `sites.bmc_reader_device_id`, table `bmcs`): add, edit and remove with address and account, linked to a computer of the site or to an agentless server record made for it; step-up and audit on every change (`bmc.create`, `bmc.update`, `bmc.delete`, `bmc.pin_reset`, `site.bmc_reader`).
  - The reader: after each hardware reading the nominated agent asks the server for its site's controllers (with the accounts, for one reading), reads each over Redfish (`agent/bmcreader`, `agent/redfish`) and posts the readings; the server stores them on the controller's row and, for a linked computer, as hardware items and events (`RecordRedfish`).
  - Certificate pinned on first use; shown, and reset in the console (step-up, audit). A changed certificate stops the reading and says so.
  - Console: site tab "Server hardware" (reader, list, readings, event log, read now, pin reset) and a controller card on the linked computer's Hardware tab.
  - Storage (controllers, volumes, drives), memory modules and batteries are read too (migration 96506, item kinds `bmc_*`); failing volumes/drives count in `raid_degraded`, the rest in `server_hardware`. Fixtures from DMTF `public-localstorage` and `public-rackmount1`.
  - Alert kind `server_hardware` "Server hardware failing" (migration 96505): failing Redfish power supplies, fans and temperatures, one alert a computer, default on, critical.
  - `docs/operations/hardware-health.md` has the operator guide.

## Proven where
- Tests only: parsers on fixtures, judge tables, script with stand-in tools, vitest, integration tests (diskselftest, hardware, monitoring) on a throwaway Postgres.
- Read on a VM: the real `chkdsk C: /scan` output and the Event 26226 message on the Windows 11 test VM (172.16.0.74): clean volume only. The saved fixture is trimmed from it.
- NOT proven on a real computer: StorCLI/PERCCLI JSON (fixtures follow the makers' published output shape; no controller in the lab), `nvme-cli` self-test, `smartctl -l selftest` JSON (written from smartctl 7.x's documented fields), chkdsk output of a volume with problems, Memory Diagnostic events 1201/1202 (documentation, not read), `smartctl.exe` on Windows, the edited `windiag.ps1` (not run; the old one was).

## Not done, and why
- Redfish (ADR-0098): A controller added without a computer gets an agentless server record (migration 96507, which also converts existing standalone rows), so alerts work on it; this migration is proven on an empty table only. The reader reads one controller after the other (up to 32 a site, 2 minutes each at most). No "Test connection" button: "Read now" asks the reader for a reading (one in 5 minutes), and the row shows the result or the reason. The account's role is not checked (ADR-0098 decision 5's warning for a non-read-only account is not built).
- Proven where: parsers and client on the DMTF mockup and a TLS stand-in controller; the service (nomination, list, targets, readings, pin, reset, audit, no secret in audit) on a throwaway Postgres with a stand-in keystore; `keystore.ReadForReader` against the real keystore process (integration test); the alert on a throwaway Postgres; the console with vitest. NOT proven: any real BMC (iDRAC, iLO, XClarity, Supermicro), the agent-to-server round trip on a real agent, and the console in a browser (no Playwright spec).
- No dedicated probing of USB bridges beyond `smartctl`'s own database.
- Web gates: `tsc --noEmit` and the touched vitest files pass; the project has no prettier gate.
