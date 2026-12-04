# Hardware health beyond disks

Besides [disk health](disk-health.md), the EasyRMM agent reads a computer's
memory modules, batteries, hardware errors, temperatures, fans, power supplies,
management controller and software RAID arrays, every 30 minutes, in the same
report as the disks. The server judges what it read; the console shows it on
the device's **Hardware** tab, below the Disks card, and the **Devices** list
has a **Hardware** column and filter beside **Disk health**. The design is in
[ADR-0065](../architecture/adr/0065-hardware-health.md) (slices 2 to 8, as the
amendments of 2026-12-03 say).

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
| **Temperatures and fans** | `hwmon` temperatures and fans (with their own limits and fault flags), thermal zones where `hwmon` shows none, Intel's throttle counters, and on a server the temperatures and fans of the management controller (IPMI, below) | A graphics card's temperature from its display driver (`D3DKMTQueryAdapterInfo`), where the driver gives one. Processor temperatures and fan speeds are **Unavailable**: they need a kernel driver, which EasyRMM does not install, or an interface Microsoft does not document |
| **Power supplies** | SMBIOS type 39: each supply's location, maker, model, rated watts and the status the firmware keeps; on a server with an IPMI device, also the controller's power supply sensors, read now | The SMBIOS records, from `GetSystemFirmwareTable` |
| **Management controller** | The kernel's IPMI device (`/dev/ipmi0`, from the `ipmi_devintf` driver), asked in-band with no password and no network: the controller's maker and firmware, its sensors. SMBIOS says whether it offers Redfish to the computer | Only whether SMBIOS lists a Redfish host interface. Windows' IPMI interface is a WMI provider, which EasyRMM does not use |
| **Software RAID** | `/proc/mdstat`: each md array's members, state and rebuild progress | Not read |

Nothing here installs a driver or runs a vendor tool, and no WMI or
PowerShell is used. Where the system exposes nothing, the card says
*Unavailable* with the reason (`no_edac`, `no_sensors`, `no_driver`,
`no_smbios`, `no_ipmi`, `needs_credentials`), not an empty list.

**A power supply's status from the firmware is as the firmware last set it**
and need not follow a failure while the computer runs. The card says where
each status comes from: *Firmware (SMBIOS)* or *Management controller, read
now*. A server that shows a supply only from the firmware is not proof that
the supply is fine.

**From inside the computer, EasyRMM reads the management controller without
a password** (IPMI, in-band). To read what only the controller knows, see
*Reading a server's management controller over Redfish* below, which needs an
account on the controller. Vendors' tools (Dell's iDRAC Service Module, HPE's
Agentless Management Service, Lenovo's XClarity) are not read.

**smartctl** is used on Linux, where an operator has installed it, for disks
EasyRMM's own readers cannot reach (behind a USB bridge, or a SAS, SCSI or
SATA adapter that does not pass ATA commands): the same facts and the same
rules, with the route shown as *smartctl*. EasyRMM never installs it, never
asks it about a disk that was read, and only runs it read-only (`-i -H -A`)
and without waking a sleeping disk. A SAS or SCSI disk's own health pages are
not read through it yet.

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
| Power supply | Non-critical status, or not connected to mains power | Critical status, or (management controller) a failure or lost input |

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

Two [alert kinds](alerts.md) read these rows (the three that read the history are
under [Degradation alerts](#degradation-alerts)):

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

## Degradation alerts

Three more kinds read the history, and open when a thing is getting worse
whatever its level is today:

| Policy kind | Opens when | Shared policy at upgrade |
|---|---|---|
| **Disk errors rising** | A disk's reallocated sectors plus NVMe media errors grew by at least the count (1 to 1,000) in the last **7 days** | *Disk errors rising*, 5, warning, **on** |
| **Disk wear rising** | A disk's used endurance grew by at least the points (1 to 100) in the last **30 days** | *Disk wear rising fast*, 5, warning, off |
| **Battery capacity falling** | A battery's wear grew by at least the points (1 to 100) in the last **30 days** | *Battery capacity falling*, 5, warning, off |

The rise is the latest sample less the lowest in the window, and two samples
are needed, so a new computer opens nothing. Wear and error counts do not fall
by themselves, so an alert resolves when the rise is no longer inside the
window (the Hardware tab's History keeps showing it), or when the disk or
battery is gone. A reading that could not be taken, or one more than a day old,
changes nothing. Like every kind they reach notification rules (choose them
under *Conditions*) and the automation engine's alert trigger.

## History and trends

The server keeps a history of the numbers worth a chart: a battery's wear, a
memory controller's and the Windows events' uncorrected error counts, and up
to 16 temperatures of a computer. Each reading adds at most one sample an hour
for each. They are kept at full resolution for `EASYRMM_METRICS_RETENTION` (7
days), then thinned to one a day (the day's worst state and its highest
number) for `EASYRMM_HARDWARE_RETENTION` (730 days), as disk readings are.
Choose **History** beside a battery, a temperature or a memory controller to
see the last 30 days as a chart, with a sentence ("Wear rose 3 points in 30
days"). The API is `GET /api/v1/devices/{id}/hardware-health/history?kind=&key=&days=`.

## Reading when you open the tab

There is no button. Opening a device's **Hardware** tab asks its agent to read
at once, instead of at its next half hour, and the cards refresh by themselves
when the reading arrives. Anyone who may see the device may open the tab; no
other right is needed. The request is allowed once in 5 minutes for a device
(a second one inside that time is ignored, and the tab shows the last
reading), is recorded in the audit log (`device.hardware_read`) when it is
accepted, and is carried to the agent once by the answer to the device's next
heartbeat (within a minute or two). A disk that timed out in the last 24
hours is still left alone until then.

## Drive self-tests

On a **Linux or Windows** computer, open a disk on the Hardware tab (select its
row). A **Self-test** section offers **Short self-test**, **Extended
self-test** and **Show self-test log**. The drive runs its own test in the
background and stays usable: a short test takes about two minutes, an extended
one can take hours and may slow the drive.

* **Linux**: the job runs `smartctl` (the smartmontools package), which
  EasyRMM never installs; where it is missing the run fails and says so. It also
  works for NVMe drives that `smartctl` can address.
* **Windows**: the agent sends the drive's own self-test command itself,
  through the storage interfaces it already reads disk health with (ATA
  pass-through for SATA drives, an NVMe protocol command for NVMe drives).
  Nothing is installed. A drive behind a RAID controller, a USB bridge or Storage
  Spaces is refused by its driver, and the run says so.
* **Who**: the permission `disk.selftest`, held by Site Administrators and up
  at their sites (a self-test writes a command to the drive, so Technicians and
  viewers do not have it).
* **How**: a signed job, shown in the Jobs list under *Drive self-tests*. It
  ends when the drive has accepted the command; a test is not started while
  one is already running. Each request is recorded in the audit log as
  `device.disk_selftest` with the disk's name and model, never its serial
  number.
* **Never on its own**: a person asks each time, or a schedule a person set
  (below). A test is never aborted, and SMART is never switched on or off.

### The result, in the disk's state

The agent reads each drive's own **self-test log** with every hardware reading
(SMART log 06h on ATA drives, log page 06h on NVMe drives that support the
Device Self-test command). Two facts show in the disk's panel: **Latest
completed self-test** (Passed or Failed) and the **power-on hours at that
test**. A test that was aborted or is still running is skipped. A drive that
keeps no log, or has never completed a test, says so and is judged on its other
facts as before.

If the latest completed test **failed**, the disk is **Failing** (reason: the
drive's own self-test failed), even where the drive's SMART status still says
passed. The disk-health alert opens as for any failing disk. The disk is healthy
again when a later test passes. Disks that EasyRMM reads through `smartctl`
(where its own readers cannot reach them) show no self-test facts yet.

### A schedule for self-tests

In **Scheduled tasks**, **New scheduled task**, choose the action **Test the
drives (SMART self-test)**, a short or an extended test, and Windows, Linux or
both. The task starts one test on every disk of each computer it reaches (the
usual choices of organization, site, devices, window, stagger and *Only if
online* apply). Disks that were not read (a virtual machine's, a container's)
and disks the report no longer lists are skipped. The task runs as its owner,
who needs `disk.selftest` at the site; each test it starts is recorded in the
audit log with `scheduled: true`. The results come with the next hardware
readings, as above.

## Windows volume scan and memory test

On a **Windows** computer's Hardware tab, the **Volume scan and memory test**
card (also for `disk.selftest`, signed jobs, each asks first and is recorded as
`device.disk_selftest`):

* **Scan volume** runs `chkdsk <drive> /scan`: an online, read-only scan of one
  volume while Windows keeps running. It repairs nothing (no `/f`, `/r`, `/x` or
  `/spotfix`). It can take a long time on a large volume. If `chkdsk` finds a
  problem the run **fails** and its output says what; a clean volume succeeds.
* **Schedule memory test** sets Windows' one-time boot sequence to the Windows
  Memory Diagnostic (`bcdedit /bootsequence {memdiag}`). The test runs **at the
  next restart**, before Windows starts, and the computer is out of use while it
  runs. **EasyRMM does not restart the computer.** Whoever restarts it next, for
  any reason, starts the test. **Cancel the scheduled test** takes the sequence
  back (`bcdedit /deletevalue {bootmgr} bootsequence`). After Windows has started
  again, **Show last result** prints the Memory Diagnostic's events from the
  System log.

## Reading a server's management controller over Redfish

A server's management controller (BMC: Dell iDRAC, HPE iLO, Lenovo XClarity,
Supermicro) knows its power supplies, fans, temperatures and event log better
than the operating system does. EasyRMM reads them over Redfish, with
**read-only** requests (ADR-0098). It never changes a controller. Everything is
done in the console, on the site's **Server hardware** tab:

1. **Choose the BMC reader.** One computer of the site with an EasyRMM agent, on
   the same network as the controllers. Its agent reads every controller of
   the site over HTTPS, every 30 minutes and when you press **Read now**. Any
   other computer is told there is nothing to read.
2. **Add each controller**: a name, its address (host name or IP address, with
   `:port` if it is not 443), and an account. On the controller, make the
   account with the **read-only** role (iDRAC "Read Only", iLO "Login" only,
   Redfish `ReadOnly`). Type the user name and password, or choose an account
   of kind *Controller account* that is already stored under Credentials. The
   password is sealed in the keystore like every credential; revealing it needs
   your second factor and is recorded, and the reader is given it for one
   reading only, never keeping it.
3. **Link it to a computer** (the server it belongs to), or leave the choice at
   *A new server record*: EasyRMM then makes a server in the site without an
   agent, named after the controller's host name, and links the controller to it
   like to any computer. A linked controller's temperatures,
   fans and power supplies appear on that computer's Hardware tab, marked as read
   through Redfish, next to what the computer reports itself (a supply read both
   ways shows twice, with its source), and its event log entries are kept once
   each. A server record without an agent shows the controller card on its page.
4. **The certificate is pinned on first use.** A controller's certificate is
   usually self-signed. The first reading pins its SHA-256 fingerprint, shown on
   the controller's row. If the controller later presents another certificate,
   reading stops and the row says *Certificate changed*, with both fingerprints.
   If you know why (new certificate, firmware update), press **Reset the
   certificate pin**; the next reading pins the new one. Changing the address
   also resets it. There is no "ignore certificate errors" switch.

Adding, changing and removing a controller, nominating the reader and resetting
a pin all ask for your second factor and are in the audit log
(`bmc.create`, `bmc.update`, `bmc.delete`, `bmc.pin_reset`, `site.bmc_reader`),
without a password. Every time the reader opens an account the keystore's read
is recorded (`credential.reveal`, by the system, with the reader's computer).
Removing a controller keeps its account under Credentials; an account a
controller uses cannot be deleted until the controller is removed.

**Alerts.** The alert *Server hardware failing* (on by default, critical, one a
computer) opens when the number of failing power supplies, fans and
temperatures that the controller reports reaches its threshold, and resolves
when none is. It counts what a controller reports over Redfish only, for a
computer a controller is linked to, a server record without an agent included, so
alerts, notifications and reports work as for any computer. It counts failing power
supplies, fans, temperatures, memory modules, batteries and storage controllers.
Failing volumes and drives that the controller reports count in the *RAID
degraded* alert. A drive that predicts its failure is failing; a drive with 10%
of its media life left or less is a warning.

**Limits.** At most 32 controllers a site; 20 seconds a request, 2 MiB an
answer, at most 16 chassis. A controller that is off or slow shows *Not read*
with the reason, never an old *OK*. A shape the parser does not know is
*unknown*. The reader has been tested on DMTF mockup files and a stand-in
controller only, not on a real controller.

## What is not read yet

* **Vendors' tools** (Dell, HPE, Lenovo) and **Windows' IPMI** (a WMI
  provider): not read. Each needs a decision of its own (a second exception to
  the no-WMI rule). **Redfish** storage, memory and batteries are read (see below).
* **Processor temperatures and fans on Windows**: no kernel driver is
  installed, and no documented interface gives them to a service. A graphics
  card's temperature is read, where its driver gives one.
* **Disks behind a hardware RAID controller**, through the controller's own
  tools: not read. `smartctl`, where installed, reads USB bridges and some
  adapters, not a RAID controller's volume.
* **Self-tests are only as good as the drive's log**: a drive that keeps no
  self-test log is not judged on it, and the NVMe Device Self-test command
  needs a controller that supports it (Identify Controller says so).
* **The Windows self-test commands, `chkdsk /scan` and the memory test have run
  on no real Windows computer yet** (see the notes of the change that added
  them for what to try).
* A **disk report** (one row a disk) is not built; the *Device health* report
  has the columns below.
* Real hardware faults have been tested with fixtures only, and the IPMI
  reader has not run against a real controller; see the notes of the change
  that added this page.
