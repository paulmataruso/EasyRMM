# fix/wu-proof38: rc.38 proof rows 3a and 3c

## 3a: the Windows Update health mark never appeared

Cause: plumbing was complete (agent reads the four services, `IngestInventoryAsync` applies `WindowsUpdateHealthTracker`, the detail
DTO and the web banner carry it; an integration test already covered the inventory path), but the services travelled **only with the
inventory**, and the inventory interval is 1440 minutes by default (`inventoryIntervalMinutes: 1440` in the device's policy). The proof's
"inventories" at 17:42 and 17:48 were the EasyRMM agent's (`/devices/{id}/inventory`), not EasyPatch's, so the EasyPatch inventory never
ran inside the 13 minutes `wuauserv` was Disabled. Windows (WaaSMedicSvc) turns it back to Manual within minutes, so a daily read
cannot catch it.

Change: `CheckInRequest.WindowsUpdateServices` (the four services, read in-process with `ServiceController`, no process started) is sent at
every check-in (60 s by default). The engine applies it with the same tracker as the inventory: it marks `services` when a required
service is disabled or missing, clears that mark at the first check-in where they are fine, and an older agent (empty list) changes
nothing. Writes happen only when the stored mark changes. The inventory keeps sending them too.

Tests: `WindowsUpdateHealthTests.A_disabled_service_in_a_check_in_marks_Windows_Update_broken_without_waiting_for_an_inventory` (engine,
whole path check-in -> tracker -> detail DTO -> cleared), `WindowsUpdateRepairTests.Every_check_in_carries_the_services_Windows_Update_needs`
(agent). Not detected by design: a service that is Manual and Stopped (normal).

## 3c: Repair Windows Update with store reset failed

Cause (on .74, as SYSTEM): `sc enumdepend cryptsvc` lists `applockerfltr` (driver, running) and `AppIDSvc` (running). While they run,
`sc stop cryptsvc` fails with 1051, cryptsvc keeps catroot2 open, and the rename fails with "Access denied". The repair went on to rename
anyway.

Change: with a store reset the repair reads the running dependents of the services (`sc enumdepend`, by state number, language
independent), stops them first (reverse start order), then the Windows Update services, renames only when everything required stopped
(otherwise it renames nothing, reports `[failed]` for the stop and for the rename, and fails the job), and always starts the Windows
Update services and then the dependents it stopped again.

Tests: `WindowsUpdateRepairTests` (order of stops and starts, stop failure leaves folders and services running, enumdepend parsing).
