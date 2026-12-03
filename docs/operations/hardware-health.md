# Hardware health beyond disks

Besides [disk health](disk-health.md), the EasyRMM agent reads a computer's
memory modules, batteries, hardware errors, temperatures, fans and software
RAID arrays, every 30 minutes, in the same report as the disks. The server
judges what it read; the console shows it on the device's **Hardware** tab,
below the Disks card. The design is in
[ADR-0065](../architecture/adr/0065-hardware-health.md) (slices 2 to 5, and
the software RAID part of slice 8).

The states are the disks': *Healthy*, *Warning*, *Failing*, *Unknown*,
*Unsupported*, *Unavailable*, and *Reported* for what is shown and not
judged. **A virtual machine is never shown as healthy for hardware it does
not have**: its batteries, error counters and sensors are *Unsupported*,
with the reason in words. A container is *Unavailable* (the agent cannot
reach the host's hardware).

## What is read, and from where

| Card | Linux | Windows |
|---|---|---|
| **Memory modules and motherboard** | SMBIOS tables from `/sys/firmware/dmi/tables/DMI`: slot, size, type, speed, maker, part number, ECC setting, motherboard | The same tables from `GetSystemFirmwareTable` |
| **Hardware errors** | The kernel's EDAC counters for each memory controller and DIMM (corrected and uncorrected errors since the computer started) | WHEA events of the System log in the last 7 days, counted by level through the Event Log API. Windows has no per-module counters |
| **Batteries** | `/sys/class/power_supply`: design and full-charge capacity, cycle count, charge, status | The battery class driver's IOCTLs: design and full-charge capacity, cycle count, charge, status |
| **Temperatures and fans** | `hwmon` temperatures and fans (with their own limits and fault flags), thermal zones where `hwmon` shows none, Intel's throttle counters | **Unavailable**: processor temperatures and fan speeds need a kernel driver, which EasyRMM does not install |
| **Software RAID** | `/proc/mdstat`: each md array's members, state and rebuild progress | Not read |

Nothing here installs a driver or runs a vendor tool, and no WMI or
PowerShell is used. Where the system exposes nothing, the card says
*Unavailable* with the reason (`no_edac`, `no_sensors`, `no_driver`,
`no_smbios`), not an empty list.

## Rules

The server applies these when a report arrives. They are decided in review
and can change without an agent update.

| Thing | Warning | Failing |
|---|---|---|
| Battery | 40% or more of its design capacity lost | 60% or more lost |
| Memory controller or DIMM (Linux) | 100 or more corrected errors since the computer started | Any uncorrected error |
| Hardware error events (Windows) | 10 or more corrected events in 7 days | Any uncorrected event |
| Temperature | At or over the sensor's own high limit | At or over its critical limit |
| Fan | — | The fan controller reports the fan as faulty |
| Software RAID array | Rebuilding or reshaping | Inactive, or members missing |

* **Wear** is the share of the design capacity the battery can no longer
  hold: `100 × (1 − full charge ÷ design capacity)`. A battery whose
  capacities could not be read is *Unknown*, never *Healthy*.
* **Corrected** hardware errors are fixed by the hardware; a few are normal.
  On Windows, events of level *Error* or *Critical* count as uncorrected and
  the others as corrected.
* A temperature without limits is *Reported*, not judged. Throttle counters
  and fan speeds are *Reported*.
* A routine check or resync of a whole RAID array is not a fault.

## Alerts

Two [alert kinds](alerts.md) read these rows:

| Policy kind | Threshold | Shared policy at upgrade |
|---|---|---|
| **Hardware errors** | Uncorrected errors (memory errors counted by the kernel since it started, plus Windows uncorrected events of the last 7 days), 1 to 1,000 | *Hardware errors*, 1, critical, **on** |
| **Battery wear** | Percentage of design capacity lost, 1 to 100; one alert for each battery | *Battery worn out*, 40%, warning, off |

Both are judged on each report (every 30 minutes). A report that could not
read the value, or that is more than a day old, changes nothing: an open
alert stays as it is. A battery alert resolves when the wear is 2 points
under the threshold, or when the battery is taken out. A hardware errors
alert resolves when the count falls under the threshold, which on Linux
happens when the computer restarts, since the kernel's counters start again.

## What is not read yet

* **Power supplies**, fans and temperatures of servers' management
  controllers (IPMI, Redfish), and vendors' tools: ADR-0065 slice 8.
* **Processor and GPU temperatures on Windows**: no kernel driver is
  installed, and the documented GPU interface has not been tried from a
  service.
* **Disks behind a hardware RAID controller**, through the controller's
  tools or `smartctl`: slice 8.
* **History and trend charts** of these facts (slice 6), and on-demand
  reads and self-tests (slice 7). Only the latest reading is kept.
* Real hardware faults have been tested with fixtures only; see the
  notes of the change that added this page.
