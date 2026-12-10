# feat/winutil: WinUtil items on a Windows computer (owner item 3, ADR-0109)

Branch `feat/winutil` from `origin/main` (rc.35). Migration `00212_winutil.sql` (renumbered 00212 at integration, and merges the
`jobs_kind_check` and `jobs_native_kind` lists with the other branches' kinds). ADR: **0109** is the next free number on main;
resolve a clash. Spec: `lp/research/winutil.md`; its recommendation and all six work packages are built.

## What is built

| WP | Where |
|---|---|
| W1 vendor, catalog, hash test | `server/internal/winutil/{upstream.go,catalog.go}`, `upstream/26.11.13/` (tag 26.11.13, commit 74607a06), `upstream/UPSTREAM.json`; tests in `catalog_test.go` |
| W2 runner (`apply`, `undo`, `check`, state capture) | `server/internal/winutil/runner.ps1`, `request.go`; `runner_pwsh_test.go` (PowerShell 7 with the Windows readers replaced) |
| W3 `HKCU` per user | runner: `Get-UserTargets`, `Mount-UserHive`, `Invoke-WuScript` (HKCU drive and profile variables per user) |
| W4 API, RBAC, audit, one-at-a-time | `server/internal/winutil/service.go`, `httpapi/winutilapi`, `rbac.PermWinUtilRun`, `00212_winutil.sql`, job kind `winutil` |
| W5 device tab, apps through the package jobs | `web/src/pages/devices/DeviceWinUtil.tsx`, `winutilText.ts`, tab wired in `DeviceDetailPage.tsx`; `winutil.test.tsx`, `web/e2e/winutil.spec.ts` |
| W6 weekly sync and denylist | `.github/workflows/winutil-sync.yml`, `scripts/winutil-sync.sh`, `TestScriptsDoNotFetchOrRunInternetCode` and `TestEveryUpstreamKeyIsAccountedFor` |

Docs: `docs/operations/winutil.md`, `docs/architecture/adr/0109-winutil-integration.md`, `THIRD_PARTY_NOTICES.md` (upstream's MIT
notice for the vendored data).

## Facts checked from primary sources

* Upstream's data files are **not strict JSON**: `InvokeScript` strings contain raw line breaks and tabs (PowerShell's
  `ConvertFrom-Json` accepts them). The loader escapes control characters inside strings only (`lenientJSON`); the sync script does
  not use `jq` to validate for that reason.
* Upstream's data calls three functions that live in its compiled code: `Invoke-WinUtilExplorerUpdate`, `Write-WinUtilLog`
  and `Invoke-WinutilThemeChange` (and reads `$sync.ThemeButton`). The runner defines them; a test fails on any other call.
* The research said "25 of 69 tweaks write HKCU". The catalog finds 30 tweak or toggle entries that need a user (HKCU paths, plus
  script steps that read `$Env:LocalAppData` and similar). `feature.json` has 12 Control Panel launchers and 3 buttons whose
  code is not in the JSON (Update reset, Network reset, NTP pool, System repair, SSH server) plus AutoLogon, the PowerShell
  profile and the winget reinstall.
* Some application ids are not plain package names: Microsoft Store ids (`msstore:...`) for winget, and Chocolatey ids
  with several packages separated by semicolons (`git;github-desktop`). The first are dropped (the app is offered under
  Chocolatey only, or not at all); the second is one job per package.
* Windows PowerShell 5.1 on Server 2025 (HV2, read only): `[Microsoft.Win32.RegistryKey]` reads (missing key and missing value
  told apart), the profile list (a loaded profile, a signed-out one, the default one), loading and unloading the Default
  profile's hive, replacing the `HKCU:` drive with another hive for a script and restoring it, and the runner's entry point with a
  check request. All worked; no hive was left loaded; the staged folder was removed.

## Departures from the research

* The research suggested a one-shot scheduled task per user for scripts that use user-context programs. None of the 69
  entries needs a process in a user's session: the per-user script steps (`icacls $Env:LocalAppData\...`, registry writes)
  run in the runner with that user's hive and profile paths. No `CreateProcessAsUser` and no task.
* **Apply is recorded as a succeeded run when some items fail**; each item's failure is kept on its row (`failed` and the
  message). A native run's result is only read when the run succeeds, and a failing run would lose the saved original values of
  the items that did change. A run fails (exit 1) only when nothing worked.
* Left out and listed in the console with the reason: BlockAdobeNet (downloads a host list when it runs), O&O ShutUp10++,
  AutoLogon (stores a password), the PowerShell profile pair, WinGet reinstall, the Control Panel launchers.
* DNS over HTTPS and "Fastest" DNS are not offered.
* `winutil.run` covers check as well as apply and undo (a check runs a job on the computer). Reading the last known state needs
  `device.view`.
* One-run-at-a-time is a check before the job is made (like the event viewer's), not a database lock; two requests in the same
  instant can both pass it.
* No Windows-only Go test of the runner (`runner_windows_test.go`): the Windows readers were exercised by hand on HV2; see the
  proof below.

## What the real-machine proof must show

On a Windows 11 on vCenter, with a user signed in and a second user signed out:

1. Apply `Dark Theme for Windows` with the restore point option. The signed-in user's theme changes at once (Explorer was told);
   `HKEY_USERS\<SID>\...\Personalize` of both users and of the default profile hold the new values; `HKCU` of SYSTEM was not
   written. No `EasyRMM_*` hive stays loaded.
2. *Check this tab* reads Dark Theme as **On**. Undo puts each user's own earlier values back (give one user dark mode first and
   see it stay), and the default profile's value is gone.
3. Apply and undo a machine item with a service (`Services - Set to Manual`) and a feature (`Windows Sandbox`, restart pending);
   `Check` reads each back.
4. DNS: set Cloudflare, check reads Cloudflare, back to Default; the adapter is on DHCP servers again.
5. A failing item (use a registry key the runner cannot write) shows **Failed** with the reason on its row and leaves the
   others applied; its undo is offered.
6. `Remove Microsoft Edge` asks for the computer's name; Windows Server shows the tweaks tab read only.
7. Install `7-Zip` through winget and Chocolatey: two software jobs; the Software tab shows it.
8. The audit log has one `device.winutil` row per run with the keys, catalog tag and body hash.
9. Run the sync workflow once by hand (`dry_run`), then without it on a fork: a pull request that vendors the newest tag.
