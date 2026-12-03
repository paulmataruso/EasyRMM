# feat-hardware-health notes

Branch `feat/hardware-health`, migration `90901_hardware_items.sql` (renumber at integration).

## For the changelog

Added: hardware health beyond disks (ADR-0065 slices 2 to 5, and software RAID from slice 8). The agent now reports, every 30 minutes with the disks, the memory modules and motherboard (SMBIOS), batteries (design and full-charge capacity, wear, cycles, charge), memory error counters (Linux EDAC) and Windows hardware error events (WHEA), temperatures, fans and throttle counters (Linux hwmon, thermal zones, Intel throttle counters), and Linux software RAID arrays. The server judges them and shows them on the device's Hardware tab below the Disks card. Two new alert kinds: **Battery wear** (one alert per battery; shared policy *Battery worn out*, 40%, off) and **Hardware errors** (uncorrected errors; shared policy *Hardware errors*, on). A virtual machine shows batteries, error counters and sensors as Unsupported with the reason, a container as Unavailable, Windows processor temperatures and fans as Unavailable (needs a kernel driver); never Healthy.

Implementation status: ADR-0065 slices 2, 3, 4, 5 done (latest reading only, no history); slice 8 only for Linux software RAID; slices 6, 7, 9 and the rest of 8 not done.

Privacy: SMBIOS memory modules (slot, size, speed, maker, part number) and the motherboard's maker, product and version are now sent to the server. No serial numbers (module, board or battery) are sent.

## What changed

* `internal/agentproto/hardware.go`: report sections `Memory`, `Board`, `Batteries`, `Errors`, `Sensors`, `RAID`, each with a `Section` state and reason; new reasons `no_battery`, `no_edac`, `no_driver`, `no_sensors`, `no_smbios`.
* `agent/hardware`: `smbios.go` (parser, plain Go), `sysfs.go` (power_supply, EDAC, hwmon, thermal zones, throttle counters, mdstat), `battery.go` (Windows battery structures), `whea.go` (event counting), `extras*.go` and `battery`/`whea`/`extras_windows.go` (Windows calls: `GetSystemFirmwareTable`, battery class IOCTLs through SetupAPI, Event Log API). No WMI, PowerShell or driver.
* Server: `hardware/items.go` (clean and judge), `device_hardware_items` table, `GET /api/v1/devices/{id}/hardware-health`, `monitoring/hardware.go` (the two alert kinds), policy validation.
* Console: `DeviceHardwareHealth.tsx` cards, policy dialog, alert wording and guide.
* Docs: `docs/operations/hardware-health.md`, ADR-0065 amendment, `database.md`, `alerts.md`.

## Decided in review (not the owner's)

Battery warning at 40% wear and failing at 60%; memory controller warning at 100 corrected errors since boot, failing at any uncorrected one; WHEA warning at 10 corrected events in 7 days, failing at any uncorrected; WHEA events counted by level, not by event ID. Hardware errors default on, battery off. Only the latest reading is kept (history is slice 6).

## What was proven where

* **Win11 test VM (172.16.0.62)**, a test binary run from a temp folder (removed afterwards; installed agent untouched): the full reader reports the VM's real SMBIOS memory (one 4 GB DIMM) and says the VM has no board record, batteries, error events or sensors as *unsupported (virtual_machine)*. Called directly (bypassing the VM gate): the Event Log query for WHEA events ran and returned 0 events, the battery-class enumeration ran and found no battery, `GetSystemFirmwareTable` returned 423 bytes.
* **This host (a VMware VM) and a Debian container**: the reader reports VMware's real SMBIOS memory (two 16 GB modules, board) and unsupported/unavailable states; in the container every section says *unavailable (container)*.
* **Fixtures only (not real hardware failures)**: SMBIOS (a real VMware table, serials redacted, plus built tables), laptop `power_supply` trees, EDAC trees with corrected and uncorrected counts, hwmon with limits and a fault, `/proc/mdstat` of a degraded and a rebuilding array (formats of the kernel documentation), `BATTERY_INFORMATION` and `BATTERY_STATUS` bytes, a rendered WHEA event. Nothing has read a real failing battery, a real ECC error or a real degraded md array; the Windows battery IOCTL path has not run against a real battery.
* Server and database: unit tests for every rule; integration tests (Record, replace, older report, row-level security, device removal, both alert kinds including hysteresis, unreadable reports and `subject_gone`, default policies, validation).

## Not done

* Power supplies, IPMI, Redfish, vendor tools (slice 8); `smartctl` for disks behind controllers (the ADR keeps it for slice 8).
* Windows processor and GPU temperatures and fans (no driver; D3DKMT untested from a service).
* History, trend charts, degradation alerts (slice 6); read-now and self-tests (slice 7); USB disks (slice 9).
* A Devices-list column for these facts (only disks have one).
* Alerts of the two new kinds, like disk health and remote access alerts, are not passed to the automation engine's alert-opened hook (only processor, memory, disk and offline are); the evaluator returns counts only.
* Agents need to be rebuilt for the report sections to appear; older agents show "Not reported yet".
