# feat-hardware-health notes

Branch `feat/hardware-health`, migrations `90901_hardware_items.sql` and `92201_hardware_history.sql` (renumber at integration).

## For the changelog

Added: hardware health beyond disks (ADR-0065 slices 2 to 5, and software RAID from slice 8). The agent now reports, every 30 minutes with the disks, the memory modules and motherboard (SMBIOS), batteries (design and full-charge capacity, wear, cycles, charge), memory error counters (Linux EDAC) and Windows hardware error events (WHEA), temperatures, fans and throttle counters (Linux hwmon, thermal zones, Intel throttle counters), and Linux software RAID arrays. The server judges them and shows them on the device's Hardware tab below the Disks card. Two new alert kinds: **Battery wear** (one alert per battery; shared policy *Battery worn out*, 40%, off) and **Hardware errors** (uncorrected errors; shared policy *Hardware errors*, on). A virtual machine shows batteries, error counters and sensors as Unsupported with the reason, a container as Unavailable, Windows processor temperatures and fans as Unavailable (needs a kernel driver); never Healthy.

Added (second pass, ADR-0065 slices 5 to 8): **power supplies** (SMBIOS type 39 on both systems, and on a server with an IPMI device the controller's power supply sensors), the **management controller** read **in-band** through Linux's IPMI device (maker, firmware, temperature and fan sensors, power supply sensors; read-only, no password, no network) with a note when SMBIOS lists a Redfish host interface, **`smartctl`** on Linux for disks EasyRMM's own readers cannot reach (only where an operator installed it; never installed by EasyRMM), a **GPU temperature** on Windows from the display driver, **history and trend charts** (battery wear, error counts, temperatures: one sample an hour for a week, then one a day for 730 days) with a History toggle beside each, **Read now** (the device's next heartbeat answer makes the agent read at once; once in 5 minutes; audited), and a **Hardware** column and filter on the Devices list. Battery, hardware error and disk health alerts now reach the automation engine's alert hook (the evaluator returns what it opened), and the automation trigger lists the two new kinds; notification rules already took any condition and have a test for the two kinds.

Implementation status: ADR-0065 slices 2 to 5 done; slice 6 done for charts and history (no degradation alerts, no report columns); slice 7 done for Read now (no self-tests); slice 8 done for software RAID, power supplies, in-band IPMI and `smartctl` (no Redfish over the network, no Windows IPMI, no vendors' tools, no hardware RAID controllers); slice 9 not done.

New API: `GET /api/v1/devices/{id}/hardware-health/history?kind=&key=&days=`, `POST /api/v1/devices/{id}/hardware-health/read` (204; 429 `read_now_too_soon`), `hardwareHealth` on each device of the list and `?hardwareHealth=` as a filter. New heartbeat answer field `readHardware`. New audit action `device.hardware_read`.

Privacy: the controller's maker and firmware revision and each power supply's location, maker, model and rated watts are sent. Serial numbers (supply, module, board, battery) are not.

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

* **Win11 test VM (172.16.0.62)**, test binaries run from a temp folder (removed afterwards; installed agent and services untouched, both still running): the full reader reports the VM's real SMBIOS memory and says batteries, error events, sensors, power and the controller are *unsupported (virtual_machine)*. Called directly (bypassing the VM gate): `GetSystemFirmwareTable` returned 423 bytes and `parsePower` found 0 supplies and no Redfish host interface; the D3DKMT path ran: `D3DKMTEnumAdapters2` answered, the first adapter's registry info answered "Microsoft Basic Display Adapter" (so the structures and calling convention are right) and `KMTQAITYPE_ADAPTERPERFDATA` answered `STATUS_INVALID_PARAMETER` (the basic driver keeps no perf data), so the sensor stays *unavailable (no_driver)*, never 0 °C. **The value 62 for that query type and the temperature units have not been confirmed against a display driver that fills the structure.**
* **Linux, a Debian 12 container with `--device /dev/sda`**: the reader says every section *unavailable (container)*; with no `smartctl` nothing is asked; with real `smartctl` 7.3 installed in the test container (by the test, never by the agent) it was found, run with the fixed arguments and its real JSON read: a VMware SCSI disk gave no ATA or NVMe data and is honestly left not read, a missing device gave exit status 1 and an error in the disk's detail. No real ATA or NVMe disk was behind it, so the ATA and NVMe JSON mapping is proven with documented-format fixtures only.
* **This host (a VMware VM)**: SMBIOS has no power supply records (*unsupported: not kept*), no `/dev/ipmi0` (*unavailable: no_ipmi*).
* **IPMI**: the protocol (Get Device ID, SDR repository with a lost reservation renewed, linear conversion with one's and two's complement, thresholds, fan fault, power supply sensor bits) against a fake controller written from the IPMI v2.0 layouts; the ioctl numbers equal the 64-bit values of `linux/ipmi.h` (`0x8028690d`, `0xc030690b`); the device code (send, poll, receive, skipped events, completion codes, timeout) against a stand-in kernel. **No real BMC was available: the reader has never run against one**, and a real controller may differ (non-linear sensors are skipped, SDR types other than 1 and 2 are not read).
* **Fixtures only (not real hardware failures)**, as before, plus SMBIOS type 39 and 42 tables built by hand, smartctl JSON written from its documented format. Nothing has read a real failing power supply, battery, ECC error or md array.
* Server and database: integration tests for the samples (one an hour, 16 temperatures, thinning by day, retention, removal with the device), history (bounds, tenancy), power supplies and controller states, read now (permission, tenancy, one in 5 minutes, no agent), the heartbeat carrying the request once, the Devices column and filter, the history and read routes through the HTTP API, the hardware alerts reaching `OnOpened`, and a notification rule naming `battery` and `hardware_errors`.
* Console: tests for the new cards, History, Read now (and its absence for a viewer), the Devices column and filter, and the words.

## Not done

* **Drive self-tests** (SMART short and extended, NVMe device self-test, `chkdsk /scan`, the Windows memory test; ADR slice 7): they write to a drive, so they need a signed job, a permission of their own and a record (feature 11's maintenance tasks and the F2 job kinds), none of which exists yet.
* **Degradation alerts** and the *Device health* report columns with CSV (slice 6): the history is stored; no alert reads it.
* **Redfish over the network, Windows' IPMI (WMI), vendors' tools** (Dell iDRAC Service Module, HPE AMS, Lenovo XClarity), disks behind hardware RAID controllers (slice 8): each needs its own decision (credentials; a second exception to the no-WMI rule) and a real machine. SAS and SCSI disks' own health pages through `smartctl` are not read.
* Windows processor temperatures and fans (no driver, no documented service-safe interface); the GPU perf data call has not been seen filling a value.
* USB disks (slice 9).
* The IPMI reader has not run against a real controller.
* The alert hook is fed by the disk and hardware evaluators; the remote-access and module-kind evaluators still return counts only.
* Agents need to be rebuilt for the new report sections and for Read now; older agents show "Not reported yet", and a server that is older ignores nothing (the new answer field is omitted).
* Owner note: an earlier owner request said no "Read now" button anywhere that makes a tab load; this one asks the agent to read hardware sooner (slice 7 of the ADR, asked for in the brief), is rate limited and hidden from people who may only view, and can be removed by deleting `ReadNow` in `DeviceHardwareHealth.tsx` if the owner does not want it.
