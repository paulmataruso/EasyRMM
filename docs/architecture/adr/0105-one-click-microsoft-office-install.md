# ADR-0105: One-click Microsoft Office install

* Status: Accepted and built (1.0.0-rc.30): the contract, the release feed, the device script, the catalog and policies, the
  five-step wizard, update, repair, change channel and uninstall, and the offline Deployment Tool upload. Not yet proven on a
  real computer: that comes from the test-VM proofs after the release.
* Asked for by the owner (2026-12-07): "a single click install app install for Office/Office 365 ... it will prompt for what
  version I want, and prompt for KMS activation information if wanted (For VL version)" and "EasyRMM needs to handle pulling
  and downloading the correct Office version that we choose to install". The rest is decided in review.
* Builds on: ADR-0028 (software catalog), ADR-0053 (`addrpolicy`), ADR-0063 (sensitive output), ADR-0092 (private packages).

## Decisions

* **D1** Office is one more manager of the existing software job (`manager: "office"`, Windows only) with the actions install,
  update, uninstall, repair and change_channel. No new job kind or install path.
* **D2** It runs as an embedded PowerShell script with signed arguments. The server owns every table (products, channels,
  languages, apps, the OS support matrix) and sends only the resolved values as one JSON argument; the script re-validates them.
* **D3** Each device downloads straight from Microsoft's Office CDN through the Office Deployment Tool (Microsoft's own
  recommended method). The server never mirrors Office.
* **D4** The ODT is fetched on the device and verified by Authenticode signature and subject, not by a pinned hash.
* **D5** Build lists come from Microsoft's release feed, read by the server through `addrpolicy`, cached, with an embedded
  fallback that offers "Newest" only.
* **D6/D7** Activation offered: volume KMS (GVLK stays; optional KMS host and port) and Microsoft 365 sign-in (optional shared
  computer activation). **No MAK in v1**; no secret is stored or sent.
* **D9** A saved catalog entry (`source = 'office'`) may carry only `closeApps = false` and `removeOld = none`.

## The contract (WP-O0)

* Product IDs, EEA forms, channels, 95 languages, the ExcludeApp list, the OS support matrix and the `removeOld` mapping live
  in `server/internal/office`, each table with the Microsoft Learn page it was copied from and the date it was read.
* `removeOld` is `none`, `msi` (`<RemoveMSI/>`: 2007 to 2016 MSI Office, Visio and Project), `c2r` (`<Remove All="TRUE"/>`:
  Click-to-Run Office only) or `both`.
* Request rules are `office.Validate`; problems are field errors keyed `office.<field>`. The support matrix is
  `office.Support` and `office.Check`: allowed, allowed with a note, or refused with one sentence; unknown builds are refused.
* The options body and the TypeScript types in `web/src/api/types.ts` (`Office*`) are the shape the console renders.

## Consequences

Later packages (job, script, catalog, wizard) build on the contract and change a table in one place.

## Status of the work

All packages (O0 to O6) are built and released in 1.0.0-rc.30; nothing has yet run on a real Office install.
Decided in review, not asked for: the five wizard steps, the 64 MiB limit of the uploaded Deployment Tool, repair as quick
repair only, and the Office row on a computer (it comes from the inventory, so it shows no update channel). The server's
lookups of Microsoft's release feed share one switch with the Chocolatey search (Settings, General, "Outbound lookups").
Uninstall needs `software.manage` on the computer and no step-up: nothing in the job is secret.
