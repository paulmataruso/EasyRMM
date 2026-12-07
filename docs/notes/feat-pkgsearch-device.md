# feat/pkgsearch-device (WP-S2)

Built from `origin/main` (rc.26 line) with `origin/feat/office-contract` merged, 2026-12-07.

## What is here
* **Job kind `software_search`** (`server/internal/jobs/software_search.go`, entry in `kinds.go`): a script kind on the existing path, hidden
  (`Listed` false), run lane and agent unchanged, no new agent capability. Migration `96520_software_search_kind.sql` adds it to
  `jobs_kind_check` (the table is 00201's constraint with the kind added; nothing else in the schema changes).
* **Scripts:** `jobs/software/search.sh` (apt, dnf; yum when there is no dnf) and `search.ps1` (Chocolatey, winget; `adminonly.ps1` is
  prepended). Each prints one JSON array. The parsers sit above a marker line, so tests run them on captured output.
* **Service:** `Service.SearchOnDevice(ctx, caller, SearchInput{Source, Q, DeviceID, Feed})` creates the job, waits for the run, reads the
  output, deletes the job. `Service.ChooseSearchDevice` is the auto-choice: online, right platform, agent can run the script, newest
  `agent_last_seen_at`, caller holds `software.manage` and device view there. `ParseSearchOutput` is the one place the computer's text is
  turned into results (untrusted: caps, control characters dropped, ids checked against the manager's package rule, 25 kept).
* **Route:** `GET /api/v1/software/package-search/device?source=apt|dnf|choco|winget&q=&deviceId=&feed=` in `jobsapi` (30 a minute per person).
* **Fixtures** (`jobs/testdata/search/`) are real output: `apt-cache search` and `apt-cache policy` on Ubuntu 24.04, `dnf search` on AlmaLinux 9
  (dnf 4) and Fedora 42 (dnf 5), `choco search` (Chocolatey 2.7.5) and `winget search` (1.11.510) on a GitHub `windows-latest` runner.
  Captured 2026-12-07 in containers named `s2fx-*` (removed) and by a throwaway workflow on the branch `feat/pkgsearch-device-fx`
  (not part of this branch; delete the branch).

## Result shape (for the integrator; S1 builds the same)
`{results: [{id, name, version, publisher, summary, source}], via: "device", deviceId, deviceName, truncated, note}`.
`source` is `apt|dnf|choco|winget`. `publisher` is always empty for the four device sources (none of the tools prints one);
`version` is empty for dnf (its search prints none) and set for apt (from `apt-cache policy`), choco and winget.
ADR-0105 section 3.5 has `{results, via, truncated, note}` plus `summary`; `deviceId` and `deviceName` are added here so the picker can say
"Results from web01's repositories" without a second call. If S1 names the route `package-search` and routes by `via`, call
`jobs.Service.SearchOnDevice` from it and drop `/device`.

## Departures from the plan
1. **Route:** `.../package-search/device`, not the one `package-search` route with `deviceId` (S1 owns that route; the integrator merges).
2. **26 items printed, 25 kept:** the scripts print up to 26 so the server can set `truncated`; the plan says "first 25".
3. **Retention:** the job is deleted by the server as soon as the answer was read (the term is a job argument), with a sweep in `Purge` as the
   safety net for a failed delete, instead of a 60 s purge of the kind alone. Run waits up to 90 s for the computer, then withdraws the run.
4. **No result table, no migration beyond the CHECK:** the output is read through the existing `ReadOutput` (system caller) and parsed in memory;
   that records one `job_run.output_view` by the system actor, which is the "one read event". The operator's own record is
   `software.package_search` (source and computer only, never the term). The web audit-label map (`StatusBadges.tsx`) is not touched (S3's file).
5. **`--count 26`** is passed to `winget search` so a broad term does not print hundreds of rows (the capture without it printed 400+).
6. **dnf has no `--`:** dnf 5 rejects it. The dash rule (no word may start with `-`) is checked before the call instead; apt gets `--`.
7. **apt versions** come from one extra `apt-cache policy` call (Candidate); the plan did not say.
8. Chocolatey `--source` is taken only when it names one of the computer's enabled sources (`choco source list`), as the plan says; the
   route's `feed` parameter carries it.
9. Winget's Match column and ids truncated with `…` by a narrow console are dropped (the id would not pass the package rule).

## Tests
* Unit (`software_search_test.go`, `_ps_test.go`): parsers on every fixture (sh under gawk, mawk, busybox awk; PowerShell 7.4 and, on the
  runner, 5.1), hostile terms (refused before any package manager runs; argument vector of a good one), `ParseSearchOutput` with hostile
  output, missing package manager.
* Windows (`software_search_windows_test.go`, runs in the existing "OnWindows" CI step): the whole script against the runner's real choco and winget.
* Integration (`software_search_integration_test.go`): auto-choice, whole path with a fake agent, hidden from the Jobs list, term not audited,
  wrong platform, other organization, site outside scope, no `software.manage`, never-answering computer, purge safety net.
