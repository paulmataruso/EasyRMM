# feat/office-script (WP-O2)

Built from `origin/main` (rc.26 line) with `feat/office-contract` (WP-O0) merged, 2026-12-07.

## What is here
* `server/internal/jobs/software/office.ps1` (about 39 KB, limit 48 KiB; asserted): the install path of the Office script.
  Request check against allow-lists, `configuration.xml` built with `System.Xml`, pre-checks, the already-installed matrix,
  ODT fetch and verification (D4), install with progress lines, still-running handling (exit 5), read-back, KMS activation
  (`ospp.vbs`), exit codes 0, 1, 2, 4, 5.
* `officeScript` is embedded in `jobs/software.go`. **ManagerOffice is not registered**: that is WP-O1's `managers` entry
  (`adminOnlyScript + officeScript`, shell PowerShell, windows).
* Tests: `office_script_test.go` (any OS with `pwsh`: about 250 cases, the support matrix compared cell by cell with
  `office.Check`), `office_script_windows_test.go` (the same cases in Windows PowerShell 5.1, the signature rule on real signed,
  tampered, Windows-signed and unsigned files, facts from the runner, whole-script refusals). Fixtures in
  `software/testdata/office/`. The Windows tests run in the existing `-run 'OnWindows'` step.
* `.github/workflows/office-canary.yml`: weekly (Mondays) and on a change to the script or the workflow. Runs `Get-OdtSetup`
  (fwlink, redirect rules, signature, extract, `setup.exe` signature and version) and checks the release feed's shape and that
  every channel's CDN folder in the script equals the feed's. Never installs Office, never runs `setup.exe`.

## Contract for WP-O1 (argument)
One argument: the request as JSON, or base64 of its UTF-8 bytes (use base64; no quoting). Fields: `action` (only `install`),
`products` (**resolved** ODT IDs, so the server has already swapped the EEA forms), `channel`, `version`, `edition`,
`languages`, `excludeApps`, `removeOld`, `closeApps`, `shared`, `acceptEula`, `activation{mode,kmsHost,kmsPort}`,
`timeoutSeconds` (the job's timeout; the script stops waiting 10 minutes before it, minimum 60 s). Send the job timeout
as 14400 for Office.

## Departures from the plan
1. **Install only.** Update, repair, change channel and uninstall, and exit 3, are WP-O5's. Any other action exits 2.
2. The script takes **resolved product IDs** (EEA swapped by the server), not `eea`.
3. **Languages are not compared** in the already-installed matrix: the registry exposes only `ClientCulture`. Excluded apps
   are compared (`<ProductId>.ExcludedApps` values, as read in review, not verified on a real Office). Same products, channel and
   edition with different languages therefore reads "already installed".
4. "Another install running" is decided from processes (`OfficeC2RClient`, `integratedoffice`, or a `setup.exe` in an
   `EasyRMM-Office-*` folder), not the `OfficeClickToRun` service: that service always runs once Office is installed.
   The "update pending" reboot sign is not checked (no registry value verified).
5. Channel GUIDs come from the live release feed (read 2026-12-07), not from the Learn page; the canary re-checks them weekly.
6. A stale `EasyRMM-Office-*` folder from an earlier run is removed at the start when its `setup.exe` has ended; on exit 5 the
   folder is left for the running `setup.exe`.
7. A removal of old Office is a separate `/configure` (RemoveMSI and Remove All) before the install, not part of the Add file.
8. The script's OS matrix is a copy of the server's (tested equal by `TestOfficeScriptPwsh`); `Ltsc` comes from `EditionID`
   ending in `EnterpriseS`.

## Not run
No Office install anywhere. The ODT download and signature path ran only through the canary workflow on GitHub (see the
branch's runs), and the Windows tests on a GitHub runner.
