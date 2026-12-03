# feat/gui-gaps

Every operator task must be doable in the web UI. A docs review found API-only features; this slice closes them.

## For the changelog

* **Settings > Job key** (new, super administrators): the key ring, the rotation under way with how many agents
  report the new key, and Start (planned, moving, leak), Finish (with the backup tick, not before 24 hours),
  Forget, Recover and Replace-lost. Each change goes through the console's step-up; the server already audited them.
  `GET /settings/job-key` now carries `devicesReporting` and `devicesTotal` in `rotation` (new `Ring.Reporting`).
* **Linux hardening, Apply and Undo** on the device's Hardening tab, laid out as the Windows tab: tick modules, then
  Apply... or Undo... opens a dialog with each module's description and risk, the apply options (firewall ports,
  fail2ban trusted addresses and EPEL, SSH password sign-in), and an agreement tick. Report-only modules and modules not
  tested on the release have no box; a release marked Check only or Not supported offers nothing. Needs `device.harden`.
* **Suppressed alerts** card on the device page, with Allow again (`DELETE /alerts/suppressions/{id}` had no caller).

## Proven

* Web: new vitest files `jobKey.test.tsx`, `hardeningChange.test.tsx`, `deviceSuppressions.test.tsx`; the whole
  `web/src` suite passes (117 files, 1226 tests); `tsc --noEmit` clean.
* Server: `jobkey_http_integration_test.go` asserts the new counts. It needs the integration database, which was not
  started here (see the report).
* Nothing was run on a real computer or the host.

## Not done

* Job key: the API has no "abandon" for a planned rotation; the only ways one ends are Finish and a leak rotation, and
  both are in the page. Per-device lists ("devices still on an older key", "Needs re-pinning") are in ADR-0057 but
  the API has no such list; the page shows counts only.
* Linux hardening is per device. The API takes many devices, but the Windows tab is per device too, so a fleet-wide
  apply was not built.

## Write routes with no web caller (audit)

Method: every `POST/PUT/PATCH/DELETE /api/v1/...` registered in `server/` compared with the paths built in
`web/src` (non-test), then checked by hand for paths built from a variable.

| Route | Verdict |
|---|---|
| `POST /settings/job-key/*` (5 routes) | needs a page: built here |
| Linux `POST /jobs/hardening` apply and undo | needs a page: built here |
| `DELETE /alerts/suppressions/{id}` | needs a page: built here (device page) |
| `PUT /devices/{id}/kind` | needs a page, not built: the device record does not carry its kind to the console, so a control needs a server field first (server or workstation override, ADR in notify/admin.go); small but touches the device queries |

All other write routes have a caller (several through a variable action, for example `/${v.action}`, which a plain
text search misses).
