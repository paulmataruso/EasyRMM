# ADR-0106: Package ID search

* Status: Proposed (2026-12-07, from the Office and package search plan, revision 2); not started. This draft only fixes the
  decisions so the packages S1 to S4 can start.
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

S1 (server search, setting) built on feat/pkgsearch-server; S2 device search, S3 picker and S4 winget index not started.
