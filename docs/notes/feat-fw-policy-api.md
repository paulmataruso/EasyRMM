# feat/fw-policy-api (FW3S): server side of the firewall wizard

## Built
* `server/internal/fwpolicy`: the wizard spec (`Normalize`, `Resolve`, `SpecSha`), `Service` (`Preview`, `RecordPreview`,
  `Apply`, `Get`, `Undo`) and the `Backend` interface that the Linux and Windows firewall modules implement and
  register with `RegisterBackend`.
* `server/internal/httpapi/fwpolicyapi`: `GET /devices/{id}/firewall/policy`, `POST .../preview`, `POST .../apply`
  (step-up), `POST .../undo` (step-up), `GET /api/v1/me/address`.
* `app.go`: one hunk (service, routes). `check-coverage.sh`: floor 85 for `fwpolicy` (measured 92 with integration tests).
* No migration: previews live in `device_changes` (status `previewed`, module `firewall_policy`). Prefix 99600 unused.

## Rules enforced on the server
* A preview is required, at most `changes.PreviewValid` old, for the same `specSha`; the apply re-resolves the spec on
  the host's current ports, so a port change since the preview gives `spec_changed`.
* The computer's name is typed for apply and undo; `device.harden`; step-up in the API.
* The host's refusals, an uncovered open session (`would_cut_session`, also derived from `sessions`), unparsed rules
  not acknowledged, a rule disabled that was not offered, and virtual networks off without acknowledgement, all stop
  the apply. Existing allow rules are never deleted (owner Q1); `keep[].disable` only for offered rules.
* `ssh` and `rdp` are expanded with the host's real ports (`Backend.Ports`). With none reported, `ports_unknown`:
  the library's 22/3389 is never used. Tests: `TestResolveUsesHostPortsNotFallback`, `TestResolveRefusesWithoutHostPorts`,
  `TestPreviewRefusals`, `TestApplyRefusals`.

## What the modules (FW3L, FW3W) must do
* Implement `fwpolicy.Backend`; register the `firewall_policy` module with `changes.RegisterModule` and the apply and
  undo actions as writes.
* Their job recorder calls `Service.RecordPreview(ctx, tx, device, opID, specSha, spec, preview)` with the preview,
  and `changes.Settle` / `MarkUndone` for apply and undo.
* The preview JSON fields the server reads: `refusals[] {code,message}`, `unparsed[] {id}`,
  `existingAllows[] {id,offered}`, `bridges[]`, `sessions[] {protocol,port,from,covered}`.

## Decided in review
* Preview results are stored by a tx-based `RecordPreview` here (a copy of `changes.Preview`'s insert), because the
  result arrives inside the job-result transaction. The integrator may fold it into `changes`.
* `specSha` hashes the spec (without opId) plus the resolved rules.
* Acknowledgement of turned-off virtual networks is the string `virtual-networks` in `acknowledged`.

## Proven
* Unit and integration tests against PostgreSQL (fake backend). Not proven on a real machine: no module backends exist
  yet; the proof runner's SK-1 to SK-3 cover that once FW3L and FW3W land.
