# feat/pkg-index notes

Built: ADR-0107 (next free number on main was 0107), migration `99400_package_index.sql` (both tables), `pkgindex`,
`pkgmanagers`, `jobs/package_managers.go` and `software/ensure-managers.ps1`, agent inventory `packageManagers`, picker and
device card.

Verified from primary sources: winget `cdn.winget.microsoft.com/cache/source2.msix` and `source.msix` are both live; v2 holds
`Public/index.db` with `packages(id,name,moniker,latest_version)` (16,862 rows). The winget-cli code was not found to name
the files; the live host is the evidence. Live fetch test (`go test -tags live`): winget, Debian 12, Fedora 43 (zst) and
AlmaLinux 9 (gz, xz EPEL) parse. Chocolatey pages are 40 entries with a skiptoken link, so a full pull is 250+ requests at one a
second. On HV2 (Server 2025) `winget source list` rejects `--accept-source-agreements` (v1.30); the script does not pass it.
No installs were done there.

Departures: Chocolatey is a full daily pull, not incremental. No Playwright spec (no new page). The step reports through a
file the agent reads, not through job output (the hidden job is deleted a minute after it ends). The agent reports state and
starts no program.

Real-machine proof must show: Server 2019, 2022, 2025, Win10, Win11, as SYSTEM through the agent: `Repair-WinGetPackageManager
-AllUsers` yields a working winget; Chocolatey installs; both present are left alone; offline gives amber reasons and the agent
install still succeeds; the card turns green after the next inventory; Repair works; index search latency and the Refresh button
on the real host.
