# feat/office-contract (WP-O0)

Built from `origin/main` (rc.26 line) on 2026-12-07.

## What is here
* `server/internal/office`: `products.go` (16 product IDs and the two EEA forms), `channels.go` (7 channels, 11 ExcludeApp IDs),
  `languages.go` (95 culture codes), `support.go` (OS support matrix, architecture rules, `ParseOS`), `validate.go`
  (`Validate`, `RemoveOld.Plan`, `ValidKMSHost`), `options.go` (`BuildOptions`, `FeedSnapshot`). Statement coverage 98.5%.
* `GET /api/v1/software/office/options` in `softwareapi` (`software.view`, no parameters, served from the embedded fallback;
  `UseOfficeOptions` is where WP-O1 plugs the release-feed cache).
* `Office*` types in `web/src/api/types.ts`.
* ADR-0105 and ADR-0106 drafts; floor entry `server/internal/office 90`.

## What was verified on Microsoft Learn (2026-12-07)
* **Product IDs:** the page that could not be fetched before now loads at
  `learn.microsoft.com/en-us/troubleshoot/microsoft-365/microsoft-365-apps/office-suite-issues/product-ids-supported-office-deployment-click-to-run`
  (updated 2026-06-25). It lists all 12 `*Volume` IDs for 2021 and 2024 used here, the four subscription IDs, and both EEA forms.
* **ODT configuration options** (2026-09-29): channels, ExcludeApp IDs, RemoveMSI and Remove, Arm and 32-bit rules.
* **Deploy Office LTSC 2024** (2026-12-02): the six 2024 IDs, `PerpetualVL2024`, Teams not preinstalled.
* **Languages** (2025-12-09): the culture-code table.
* **OS matrix:** support.microsoft.com "Office suites for enterprise ..." (LTSC 2024 and 2021 rows) and "System requirements for
  Microsoft 365 for business ..." (Windows 11, Server 2025, Server 2022); Learn "Windows Server end of support and Microsoft 365
  Apps" and "Windows 10 end of support and Microsoft 365 Apps" (both 2026-12-02).

## Not verified (these cells are the plan's reading or my call)
* `learn.microsoft.com/en-us/office/ltsc/2024/update`, `.../ltsc/2024/system-requirements` and `.../ltsc/2021/system-requirements` returned
  404. So "Visio and Project LTSC may use Current, MonthlyEnterprise or SemiAnnual" and "Publisher is not in LTSC 2024" are the
  plan's statements, not re-read.
* Windows 10 LTSC 2019 and 2016 for Microsoft 365 Apps are refused because no page covers them.
* Plain Windows 10 for LTSC 2021 is allowed with a note (it was listed before Windows 10 support ended); refused for LTSC 2024.
* The web types were not type-checked (no `node_modules` in this worktree); they are plain interfaces.

## Departures from the plan
1. Products carry `role` (suite, visio, project) beside `family`; the plan's family value "addon" is not used.
2. `removeOld` is `none|msi|c2r|both` as in section 3.2 (the plan's section 5 says "all" once; not used).
3. `BetaChannel` is refused (Learn: not a supported build); the plan did not list it. CurrentPreview and SemiAnnualPreview are
   offered with `preview: true`.
4. A mixed job (Microsoft 365 suite with an LTSC Visio or Project) is allowed; it must use KMS, and shared computer
   activation is refused for it.
5. The EEA product ID may not be named in a request; only `eea: true` swaps it.
6. `OfficeSoftwareInput` is a new type; `SoftwareManager` is not widened to "office" yet (that belongs to WP-O3, so no
   existing `Record<SoftwareManager, ...>` breaks).
7. Support verdicts have a third state (allowed with a note) for Windows 10 and Server 2022 with Microsoft 365 Apps.
8. No migration (range 96000) was needed: the contract touches no table.
9. `Validate` takes an `Env` (OS, known-build check, unattended flag) so WP-O1 and WP-O4 call the same function.
