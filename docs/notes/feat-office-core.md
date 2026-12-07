# feat/office-core (WP-O1)

Built from `origin/main` (rc.26 line) with `origin/feat/office-contract` (WP-O0, 14f7e9f2) merged, 2026-12-07.

## What is here
* `server/internal/office/releases.go`: the release feed client and cache. `ParseFeed` (1 MiB cap, only the channels EasyRMM
  offers, only `16.0.n.n` builds, newest first, at most 20 per channel), `Feed` (6 h cache, retry after 15 min, last good
  body on disk under `<DataDir>/office/office-releases.json`, embedded fallback when there is none). The client is
  `addrpolicy.NewClient` in Organization mode (public addresses only, no redirects, no proxy), the URL is fixed in code, and
  the error never carries it. `Feed.Options` is `GET /software/office/options` from memory; `Feed.Known` is `Env.KnownBuild`.
* `office/script.go`: `Resolved.ScriptInput/ScriptArg` (the one JSON argument), `PackageName`, `Label`.
* `jobs/software.go` and `jobs/software_office.go`: `ManagerOffice`, `Software.Office`, `check`, `label`, `args`, rules, the
  support-matrix refusal per device before the job exists (from `device_inventory` OS name and kernel, and `agent_arch`),
  the `savedFrom` organization check, audit details, default timeout 4 h. `Service.SetOfficeFeed`.
* `app/officefeed.go` and `app.go`: the feed is made, run, given to the jobs service and to the options route.
* `docs/security/threat-model.md`: a row for the feed and the device downloads.
* Tests: `office/releases_test.go` (the real feed saved as `office/testdata/releases.json`), `jobs/software_office_test.go`,
  `jobs/software_office_integration_test.go`.
* `web/`: `npm ci` and `tsc --noEmit` ran clean on O0's types; no change was needed.

## Departures from the plan
1. **`office.ps1` is a stand-in.** `officeScript` in `jobs/software_office.go` is `adminonly.ps1` plus a script that says the
   build has no Office script and exits 1. WP-O2 replaces the variable with the `go:embed` of `software/office.ps1` (one line).
2. **New file `jobs/software_office.go`** (the §7 row names only `software.go`), and one field in `jobs/service.go`, to keep
   O2's edits of `software.go` apart from this package.
3. **The off switch is a settings row, `office.feed_enabled` (JSON false = off), with no console control yet.** Lookups are
   on by default. It needs a place in the console (GUI-only rule); S1 adds an instance setting for outbound lookups, so the
   integrator should merge the two into one switch and one control.
4. **A pinned build is refused when no feed is loaded** (lookups off, or nothing read yet): "Newest" only, as the plan says
   for the fallback.
5. **A computer with no inventory row is refused** ("has not reported its Windows version yet"); the plan said unknown builds
   are refused. Actions with no product (update, repair, uninstall) skip the matrix.
6. **`savedFrom` of another organization shows "does not exist"** to an organization's own administrator (row-level
   security hides it); a caller who sees both gets "belongs to another organization". `source = 'office'` rows only exist
   after WP-O4, so until then any `savedFrom` is refused; the integration test widens the check constraint itself.
7. **The action is `update` for Office** (the plan's list), while other managers keep `upgrade`.
8. **`Software.Office` is a pointer** so `Software` stays comparable (policies group by it). WP-O4's policy grouping must
   compare the request's content, not the pointer.
9. **Arguments:** the device gets `[<json>]`, not `[action, package, ...]`; the action is inside the JSON. WP-O2 should
   test the script with a quote-bearing JSON argument through `powershell -File`.
10. **No migration** (range 96100 unused).
11. A scheduled step (`schedule`) can already carry an Office `Software` through `Software.Check`; the unattended rule of D9
    is for saved entries and policies (WP-O4), not for schedules, and was not added here.
12. The feed's `Beta` and `PerpetualVL2019` channels are dropped when parsing.
