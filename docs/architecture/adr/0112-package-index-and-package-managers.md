# ADR-0112: Package index and default package managers

* Status: Built (1.0.0-rc.36; not yet proven on a real computer). Completes S4 of ADR-0106.
* Asked for by the owner (2026-12-10, items 9 and 10): fast package search and autocomplete for winget, Chocolatey, apt and
  dnf; winget and Chocolatey installed and verified as part of the Windows agent. The rest is decided in review.
* Builds on: ADR-0106 (package ID search), ADR-0053 (`addrpolicy`), ADR-0028 (software).

## Decisions

* **D1** The server keeps its own searchable index in PostgreSQL (`pg_trgm`): table `package_index(source, release, id, name,
  version, summary, extra)`, one set of rows per package manager and OS release. Search is prefix first, then substring,
  then near match (typo), 25 results. The route `GET /api/v1/software/package-search` reads the index first and falls back
  to the old paths (live Chocolatey lookup, search on a computer) when the index has nothing. `via=device` asks for a
  search on a computer explicitly (private feeds).
* **D2** Sources, all fixed hosts through `addrpolicy` (redirects only to the list, https only, size caps): winget
  `cdn.winget.microsoft.com/cache/source2.msix` (format 2, `Public/index.db`, table `packages`; read with pure-Go SQLite);
  Chocolatey OData feed, 40 packages a page, one page a second; apt `Packages.gz` of main and universe (Ubuntu, with
  `-updates`) or main (Debian); dnf `repomd.xml` then `primary.xml` (gz, xz or zst) for Fedora, AlmaLinux and Rocky
  (BaseOS, AppStream, EPEL).
* **D3** Only releases in use are indexed (from the OS the agents report); winget and Chocolatey always.
* **D4** Refresh: daily and on first sight (hourly check, one server by advisory lock), "Refresh index" in the picker
  (`POST /api/v1/software/package-index/refresh`, `software.manage`, audited, 202), conditional requests (ETag, repo
  checksums) skip unchanged data. A run upserts and deletes unseen rows in one transaction; a failed run keeps the old rows
  and shows its reason. The instance switch for lookups turns refreshing off.
* **D5** Item 10 is not done in the MSI. The server sweep (`pkgmanagers`, every 5 minutes) has a Windows computer that is
  online run the "ensure package managers" step (`ensure-managers.ps1`, a hidden job of the existing script path) when its
  inventory does not show both working: it installs winget (`Repair-WinGetPackageManager -AllUsers`, which also covers
  Server 2019 and 2022) and Chocolatey (official install script), verifies both (`--version`, `winget source list`), and
  writes `%ProgramData%\EasyRMM\package-managers.json`. The agent reads that file and checks the programs still exist, and
  reports `packageManagers` in the inventory (it starts no process). The device page shows it with a Repair button. A
  failure never touches the agent install. Retries back off 6, 12, 24, up to 72 hours; healthy computers are renewed weekly.

## Consequences

New dependencies: `modernc.org/sqlite`, `klauspost/compress` (zstd), `ulikunitz/xz`. The winget source file names were checked
on the live host (`source.msix` format 1 and `source2.msix` format 2 both exist); the server reads format 2.
