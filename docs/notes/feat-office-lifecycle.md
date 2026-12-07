# feat/office-lifecycle (WP-O5)

Base: `origin/main` with `feat/office-catalog` (O4, O3, S3, S1, O1, O0) and `feat/office-script` (O2) merged. The only textual conflict was the ADR index (kept both rows). The semantic one was `officeScript`: O1's stand-in is gone; the embedded scripts are joined (below).

## Built
- **Script:** `software/office-manage.ps1` (update, repair, change channel, uninstall, exit 3, partly installed), joined into `office.ps1` before its closing call by `joinOfficeScript` (`software_office.go`). Two files keep each under 48 KiB; the joined body plus `adminonly.ps1` stays under 64 KiB (tested).
  - repair: `OfficeClickToRun.exe scenario=Repair platform= culture= forceappshutdown= RepairType=QuickRepair DisplayLevel=False`;
  - update: `OfficeC2RClient.exe /update user ...` (no build named), or `/configure` with `Version` (a pinned build);
  - change channel: `/configure` with the new channel and `MatchInstalled`, then an update request when the registry still shows the old channel;
  - uninstall: `<Remove All="TRUE"/>`, or `<Remove><Product/></Remove>` when products are named;
  - exit 3 no Click-to-Run Office (update, repair, change channel; uninstall of nothing is 0); a Click-to-Run key with no `ProductReleaseIds` is "partly installed: run Uninstall, then Install" (exit 1, uninstall still works); exit 2 refusals (apps open, restart pending, another install running, family change, unknown channel); exit 5 at the script's own deadline.
- **Argument encoding:** base64 of the JSON (`Resolved.ScriptArg(timeout)`); the script reads base64 or JSON. Tested through `powershell -File` (`TestOfficeMainOnWindows`). `ScriptInput` gained `timeoutSeconds` so the script's deadline is the job's limit less 10 minutes (it was always 4 h before).
- **Web:** `DeviceOffice.tsx` (Office row, `MenuButton`, one small dialog per action) on `DeviceSoftware.tsx`.
- **Permissions:** `software.manage` per device, no step-up (nothing secret), as the plan says. No server change was needed; an integration test pins it.

## Departures from the plan
1. **"Reuse office-update.ps1's function":** that library script has a param block and no function, so it cannot be dot-sourced into a job. `Invoke-OfficeClientUpdate` makes the same request (same client, arguments and refusals) and `TestOfficeUpdateMatchesLibrary` fails if either file drifts.
2. **"Reuse office-version.ps1's reader":** not run on the device. The row is drawn from the inventory's installed-programs list, the same Uninstall-key entries the library script takes its product names from. So the row shows products, version and bitness but **not the channel**, and cannot tell a partly installed Office; Change channel asks for the channel and the script reports "partly installed" when it runs. A live read (a job per page view) was rejected under the "no Read-now" ask.
3. **Repair is quick repair only.** `FullRepair` needs a request field, validation and a UI choice; left out rather than half-built.
4. **Update to a pinned build and Change channel with languages** are in the script; the row only asks for "newest" and a channel.
5. Edited O3's notes: the five wizard steps were decided in review, not "as the owner listed".

## Not verified
- Nothing ran on a real Office: the script cases are fixtures and mocked `Get-OfficeFacts`. Repair, channel change and uninstall need the vCenter proofs.
- `OfficeClickToRun.exe scenario=Repair` returning only when the repair ends is assumed; if it hands off to the service and exits, the job reports done early.
