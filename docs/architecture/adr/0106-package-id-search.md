# ADR-0106: Package ID search

* Status: Accepted and built (1.0.0-rc.31), except the winget index (S4), which ADR-0112 builds (a server index for all four sources). The server search, the
  search on a computer, the picker and the one outbound-lookups switch are in.
* Asked for by the owner (2026-12-07): "why is there no autocomplete/search when you start typing the 'Package ID' when you add
  a software source via Chocolatey, apt and dnf". The rest is decided in review.
* Builds on: ADR-0028 (software catalog), ADR-0053 (`addrpolicy`).

## Decisions

* **D11** A mix behind one picker. The public Chocolatey community catalog is searched by the server through its OData
  endpoint (fixed host `community.chocolatey.org`, `addrpolicy` client, cache, body cap, rate limits, an instance switch that
  turns lookups off). apt, dnf, private Chocolatey feeds and Windows winget are searched on a device: a hidden
  `software_search` job on the existing embedded-script path (no agent release), on a device the picker chooses and the
  operator can change. The winget community index is a later, optional package (S4).
* Only the search term leaves the server; it is not logged or audited. The picker accepts a typed value that is not in the
  results, so offline or private packages are never blocked.
* One generic `AsyncCombobox` and one `PackageIdPicker` replace every plain Package ID field; a test fails if one remains.
* API: `GET /api/v1/software/package-search?source=&q=&deviceId=` (`software.manage`; 2 to 64 characters from a fixed set;
  25 results; rate limited per user and per instance).

## Status of the work

S1 (server search and setting), S2 (search on a computer) and S3 (picker) are built and released in 1.0.0-rc.31. S4 (a
winget index on the server) is not started: winget is searched on a computer. There is one route,
`GET /api/v1/software/package-search`; it answers Chocolatey from the server and everything else from a computer (with
`deviceId`, or an online one the server chooses), 30 searches a minute for each person. The setting that turns the
server's lookups off is the same one that turns off the Office release feed.
