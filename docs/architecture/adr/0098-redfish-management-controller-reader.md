# ADR-0098: Reading a server's management controller over Redfish

* Status: Accepted in review (2026-12-04); built except storage and memory
  resources (see "Status of the build"). Written first, as ADR-0065 asks
  ("each needs its own decision").
* Builds on: ADR-0065 (hardware health, slice 8: SMBIOS type 42 says only that
  a controller offers Redfish; in-band IPMI), ADR-0081 and ADR-0079 (the
  keystore and the credentials it holds), ADR-0063 (who sees output).

## Context
A server's management controller (BMC: Dell iDRAC, HPE iLO, Lenovo XClarity
Controller, Supermicro BMC) knows what the operating system does not: power
supply and fan faults, temperatures at the chassis, RAID controller and drive
health behind a controller the agent cannot see, memory faults the firmware
has logged. ADR-0065 reads what it can from inside the computer: SMBIOS, the
kernel's IPMI device, StorCLI/PERCCLI. Two gaps are left:

* A computer whose IPMI device is not there or not loaded (Windows has no
  in-band IPMI reader here).
* Anything the in-band path does not carry: sensor thresholds the vendor set,
  vendor drive and controller health, the system event log.

Redfish (DMTF DSP0266, a REST API over HTTPS with JSON bodies) is the
standard way to read all of it, and every current BMC offers it. The cost is
that it needs **the controller's address and an account on the controller**,
which EasyRMM does not have and the in-band readers never needed.

## What Redfish gives (read from the DMTF standard and its public mockups)
All reads are `GET`. The paths are the same across vendors; the content of each
resource differs in places, so each parser is written against samples from the
vendors named above, not against the standard alone.

| Need | Resource | Fields read |
|---|---|---|
| The computer and its overall health | `/redfish/v1/Systems/{id}` | `Status.Health` and `Status.HealthRollup` (OK, Warning, Critical), `PowerState`, `Model`, `BiosVersion` |
| Temperatures and fans | `/redfish/v1/Chassis/{id}/Thermal` (older) or `ThermalSubsystem` (2020+) | `Temperatures[].ReadingCelsius`, `UpperThresholdCritical`, `Fans[].Reading`, each `Status` |
| Power supplies | `/redfish/v1/Chassis/{id}/Power` (older) or `PowerSubsystem/PowerSupplies` | `PowerSupplies[].Status`, `LineInputVoltage`, `PowerCapacityWatts` |
| Drives and RAID controllers | `/redfish/v1/Systems/{id}/Storage/{id}` and `Drives/{id}` | `Drives[].Status`, `PredictedMediaLifeLeftPercent`, `FailurePredicted`; `StorageControllers[].Status`; `Volumes[].Status` |
| Memory | `/redfish/v1/Systems/{id}/Memory/{id}` | `Status`, `ErrorCorrection` |
| The controller's log | `LogServices/*/Entries` | `Severity`, `Created`, `Message` (a bounded, recent window) |

Every resource carries `Status` = `{State, Health, HealthRollup}`. EasyRMM
maps `OK` to *healthy*, `Warning` to *warning*, `Critical` to *failing*, and
any other value or a missing `Status` to *unknown*, never to healthy (the same
rule as every other reader in ADR-0065). The items land in the existing
`device_hardware_items` kinds (`psu`, `sensor`, `controller`, `raid_*`) with the
route `redfish`, so the console and the alerts need no new concept; a fact read
by two routes (an in-band IPMI sensor and the same sensor over Redfish) is
shown once, Redfish winning where it answers, and the route is shown.

## Decision
**Read-only, through the agent, with credentials the keystore holds.**

1. **Who talks to the controller: an agent, not the server.** A BMC sits on a
   management network that the EasyRMM server usually cannot reach and that
   should not be opened to it. The agent of the computer the BMC belongs to
   reaches it over the host interface (Redfish host interface, SMBIOS type 42,
   already detected) where the computer offers it, or over the management
   network where it is routed. For a controller no managed computer can reach
   the agent of a chosen computer on that network is its **reader** (one
   per controller, chosen in the console).
2. **Credentials.** One account per controller, with the *read-only* role
   (Redfish `ReadOnly`; iDRAC "Read Only"; iLO "Login" only), kept in the
   keystore as a credential of a new type `bmc` (ADR-0081's levels apply:
   organization or site). The console's connection test warns when the account is
   not read-only (see 5). The secret reaches the agent only for a reading: it is sent
   sealed with the job that carries the reading, held in memory for the run and
   never written to disk or to the agent's log.
3. **Session, not Basic.** The agent opens a Redfish session
   (`POST /redfish/v1/SessionService/Sessions`), reads with the session token
   and deletes the session (`DELETE` of the session) at the end. Where the
   controller offers no session service the agent falls back to HTTP Basic.
4. **TLS.** A BMC's certificate is usually self-signed. The console shows the
   certificate's SHA-256 fingerprint on first connection and the operator
   *trusts that fingerprint* (stored with the credential); a later change of
   fingerprint stops the reading and says so. No "ignore certificate errors"
   switch.
5. **Only reads.** The agent sends `GET` (and the session `POST`/`DELETE`
   above) and nothing else: no `Actions`, no `PATCH`, no `PUT`. The path list is
   fixed in the agent and checked before each request, as the disk commands
   are (ADR-0065's command lists). A "Test connection" in the console reads
   `/redfish/v1/`, the role of the account (`/redfish/v1/AccountService`) and
   warns when the account is not read-only.
6. **Bounded.** One reading every 30 minutes (the hardware loop), a 20-second
   limit per request, 2 MiB per body, at most 16 chassis and 128 drives per
   controller; a controller that is slow or off yields *unknown* with a reason
   (`timeout`, `io_error`), not an old healthy.
7. **Audit and permission.** Adding, changing or testing a controller's
   credentials needs `credential.edit` at the site and step-up; each is audited
   (`device.bmc_credential`) without the secret. Reading the health needs
   nothing more than seeing the device.
8. **Vendors.** The first slice supports the common read paths above on Dell
   iDRAC 9, HPE iLO 5 and 6, and Supermicro X11 and later; each vendor gets
   fixtures from its published API reference or the DMTF mockups, and nothing
   vendor-specific is guessed. A controller that answers in a shape the parser
   does not know is *unknown* (`bad_answer`), never healthy.

## Fixtures and proof
No test controller exists in the lab (the vCenter test VMs have none). The
parsers are built from public samples (the DMTF Redfish mockups, and the
examples in the vendors' API references) kept under `agent/hardware/testdata/`, and proven on a real
controller only when the owner gives access to one. Until then the reader
is **tests only**, and the console says "read through Redfish" only for
readings that came from a controller.

## Decided in review (2026-12-04)
These settle the questions this record first left open; they are decisions
taken in review, not the owner's words.
* **Where the reader runs:** on an agent the operator nominates for each site,
  the *BMC reader*, a device on the same network as the BMCs. It reads over
  HTTPS from that agent (decision 1 above, the host-interface case is dropped
  from the first slice). Certificate pinning on first use is allowed: the pin
  is shown in the console and can be reset there.
* **Credential:** a new `bmc` credential type, sealed in the keystore like the
  others. Revealing it needs step-up and is audited; it is used only by the
  reader job.
* **Log:** the BMC's System Event Log entries become hardware events on the
  server's device record, deduplicated by entry id. Power supply, fan,
  temperature and battery health become hardware items that feed the existing
  alerts.
* **Linking:** a BMC can be linked to an existing device, or, without one, to a server record
  without an agent made for it (see "No standalone path").
* **Fixtures:** from the DMTF Redfish mockups (BSD-3-Clause, attributed in
  `testdata`). Not yet fetched (see Status).

## Status of the build (2026-12-04)
Built, in this order of the plan:
* **Fixtures** from the DMTF mockup `public-rackmount1` (BSD-3-Clause; notice in
  `THIRD_PARTY_NOTICES.md`): `agent/hardware/testdata/redfish/`.
* **The agent's client and parsers** (`agent/redfish`): HTTPS with the
  certificate pinned by SHA-256 (the first one seen is reported, not trusted
  silently), a session with a Basic fallback, GET-only on a fixed path form
  (nothing outside `/redfish/v1/`, no `..`, only `$skiptoken` as a query), 20 s
  and 2 MiB limits, bounded members and log pages; parsers for the system,
  Thermal, Power, ThermalSubsystem fans, PowerSubsystem supplies and log
  entries, into the hardware report's own sensor, power supply and event types.
* **The server side** (`hardware.RecordRedfish`, migration `00184`): a reading
  becomes sensor and `psu` items (chip and source `redfish`, judged by the same
  rules; the in-band items stay) and hardware events kept once by entry id.

Built after that (decided in review, 2026-12-04):
* **The `bmc` credential kind** (migration `00185`): sealed like the others;
  the generic reveal (step-up, reason, limits, audit) is unchanged. The one other
  use is `keystore.ReadForReader`, for the system caller only, for a credential of
  kind bmc only, audited per opening (`credential.reveal`, actor "bmc reader",
  with the reader's device) in the transaction that asks the keystore. A
  credential a controller uses cannot be deleted.
* **The reader's nomination and the BMC list** (`sites.bmc_reader_device_id`,
  table `bmcs`; package `server/internal/bmc`, routes `/api/v1/sites/{id}/bmcs`,
  `/sites/{id}/bmc-reader`, `/bmcs/{id}`, `/bmcs/{id}/pin/reset`,
  `/bmcs/{id}/read`, `/devices/{id}/bmc`). Every change needs `site.manage` at the
  site and step-up (the credential's own `doc.manage` applies to a new
  account); each is audited without a secret. A controller is linked to a computer of
  the same site (one controller a computer) or to a server record without an agent made for it; the last
  reading is also kept on the row. At most 32 a site.
* **The reader job** is not a job but a second pass of the agent's hardware
  loop (`agent/bmcreader`): after each hardware reading (30 minutes, and when
  a person asks) the agent posts `/api/agent/v1/bmc/targets`; the server answers
  only the site's nominated reader, with each controller's address, pin and the
  account opened for this reading (never written to a job row, so no secret sits
  in the database beside the job); the agent reads each controller with
  `agent/redfish` and posts the readings to `/api/agent/v1/bmc/readings`. A
  controller whose account cannot be opened shows *Not read: access denied*.
* **Pinning on first use:** the first reading that reads pins the certificate; a
  failed reading that presented another one records it as seen, and the console
  shows both. **Reset the pin** (step-up, audited with both fingerprints) clears it;
  changing the address clears it too.
* **Console:** the site's *Server hardware* tab (reader, list, add, edit,
  remove, read now, pin reset, the reading, the event log) and a controller card on
  the linked computer's Hardware tab, which also shows the Redfish items in the
  existing temperature, fan and power cards.
* **Alert:** `server_hardware` (migration `00186`): one alert a computer while
  controller-reported power supplies, fans or temperatures are failing; default on,
  critical. Counted from the Redfish items only (in-band items do not count). Batteries, memory and storage were added later (see below).

* **Storage, memory and batteries** (decided in review, migration `00187`): the
  agent also reads the system's Storage (controllers, volumes, drives), Memory
  and the chassis' PowerSubsystem batteries, bounded (128 drives, 64 volumes a
  storage, 128 modules, 256 parts), into `RedfishPart`s; the server judges them
  as items of kinds `bmc_controller`, `bmc_volume`, `bmc_drive`, `bmc_memory`,
  `bmc_battery` (keys `redfish:<id>`; Critical is failing, Warning warning, no
  word unknown; a drive that predicts failure is failing, one with 10% media life
  or less a warning). Failing volumes and drives count in `raid_degraded`; failing
  controllers, memory modules and batteries in `server_hardware`. Fixtures: the
  DMTF `public-localstorage` mockup (storage, volumes, drive, memory) and
  `public-rackmount1` (battery).

* **No standalone path** (decided in review, migration `00188`): a controller
  always belongs to a device. Added without a computer, it gets a server record
  without an agent (role server, platform other) in its site, named after the
  controller's host name; standalone records that existed became such records.
  Alerts, row security, notifications and reports work on it unchanged
  (`bmcs.device_id` is NOT NULL, ON DELETE CASCADE).
Proven by tests on the mockup's files, a TLS test controller and a throwaway
Postgres only; no real BMC has been read.

## Consequences
* The hardware tab gains servers' own view of power, cooling, RAID and memory
  where the in-band readers see nothing; the cost is a credential per
  controller, which is why it is opt-in per controller.
* A new credential type and a new agent reader (an HTTPS client with a pinned
  fingerprint) are added; neither exists today.
* Nothing here changes a controller: it never reboots, resets, updates
  firmware or clears a log.

## Not decided here
Writing to a controller (power actions, boot device, virtual media), firmware
updates and IPMI over the network (LAN+) are not part of this record.
