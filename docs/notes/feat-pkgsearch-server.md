# feat/pkgsearch-server (WP-S1)

Built from `origin/main` (rc.26 line) plus `feat/office-contract`, 2026-12-07.

## What is here
* `server/internal/pkgsearch`: Chocolatey community OData client (fixed host, `addrpolicy` Organization mode with no
  approvals, 8 s timeout, 256 KB body cap read entry by entry, fields clipped, bad IDs dropped), 5-minute LRU cache (500
  terms), single-flight, 30/min per user, 60/min outbound, stale answer on error, no logger. Coverage 93.8%, floor 90 added.
* `GET /api/v1/software/package-search?source=&q=&deviceId=` (`software.manage` anywhere), `softwareapi/search.go`.
* Instance setting `software.package_search` (row in `settings`, absent = on), `GET`/`PUT /api/v1/settings/package-search`
  (`settings.manage`, audited as `settings.package_search_update`). Web: a "Package search" card in Settings, General.
* Threat model section, ADR-0106 status line, fixture `testdata/search_7zip.xml` (real page, 2026-12-07).

## The search API shape (for S2 device search and S3 picker)
`GET /api/v1/software/package-search?source=choco|winget|apt|dnf&q=<2..64 chars>&deviceId=<optional uuid>` returns:

```
{ results: [{id, name, version, publisher, summary, source}],   // at most 25; summary at most 200 chars; text only
  via: "index" | "device",
  truncated: bool,      // more than 25 matched
  disabled: bool,       // instance switch off: results empty; offer only a search on a computer, show note
  note: string }        // a sentence for people, or ""
```
Types: `PackageSearchResponse`, `PackageSearchResult`, `PackageSearchSource` in `web/src/api/types.ts`. Errors: 422 bad `q`
or source, 429 with Retry-After (codes `search_rate`, `search_busy`), 503 `search_unavailable` (keep the typed value).
`pkgsearch.ValidTerm` is the one term rule; S2 should call it.

**Routing:** `choco` with no `deviceId` is answered by the index. Every other case goes to `softwareapi.DeviceSearch`, set
with `API.UseDeviceSearch` (S2 wires it in `app.go` and returns the same `pkgsearch.Response` with `via:"device"`). Until S2
lands those cases answer 422 on `source`.

## Departures from the plan
* No migration: the switch is a row in the existing `settings` table (range 96510 unused).
* The setting is on the **General** tab as a card, not a new page; it needs `settings.manage` (super administrator).
* A body over 256 KB is not an error: the entries that arrived whole are kept and `truncated` is set.
* Response gained `disabled`; `via`/`truncated`/`note` as planned. Lookups off is a 200 with `disabled:true`, not an error.
* Address policy: `Organization` mode with no approvals, so no new fixed-host mode in `addrpolicy`; the host is fixed by the
  URL the service builds and the checks refuse internal answers.
* `server/internal/software/pkgsearch_setting.go` holds the setting's DB code (no integration test run here: no database).
* Web tests ran with `vitest` general tab only; eslint could not run in this checkout.
