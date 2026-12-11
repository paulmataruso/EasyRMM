# fix/pkg-device-search (rc.38 proof rows 2e, 2d)

## 2e: live (device) package search "0 items"

Not a product fault. The proof script (`lp/r38_ix.py`, line 13) counted `r.get('items')`, but the package-search
response key is `results` (`pkgsearch.Response`). The 200 in 4.7 s was a real search that returned results.

Reproduced on EASYRMM-W11 (.74) as LocalSystem (one-off scheduled task, removed afterwards): the unchanged
`adminonly.ps1 + search.ps1` run with `winget 7zip` found the newest App Installer copy (1.30.319.0) under
`C:\Program Files\WindowsApps`, and printed 12 packages (7zip.7zip first). The raw `winget search` table
(4 columns incl. Match) was captured too; the existing parser fixtures `testdata/search/winget-7zip.txt` already
carry the same output. No PATH, agreement, encoding or parsing fault found. The Chocolatey path uses the same
runner and parser structure; no fault found by reading it (not run on .74).

Changes: a Go test with the real SYSTEM answer (`TestParseSearchOutputRealWingetAnswer`), and a note when a
search succeeds with no match ("Nothing in <computer>'s ... matches that."), so an empty list is never silent.
Failures already carried a clear note (script's first line, timeout, not installed).

## 2d: audit row without organization

Left as is. Other server-wide actions (for example `settings.package_search_update`) are written without an
organization too; none records the actor's organization. The refresh is server-wide, so it stays system scope.
