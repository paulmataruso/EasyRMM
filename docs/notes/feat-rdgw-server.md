# feat/rdgw-server (G4a): the Remote Desktop app's server side

Base: `feat/rdgw-adr` (ADR-0107, contract `native` section, migration 97600) with `feat/hyperv-console-oneclick` (A8, 97400)
and `fix/hyperv-relay-keepalive` merged. The contract copies were regenerated after the merge (`gen.sh`).

## What changed (for the changelog)

* **The download.** `POST /api/v1/devices/{id}/remote-desktop-app` (package `httpapi/rdgwapi`, registered with MeshCentral off) and
  `POST /api/v1/hyperv/hosts/{id}/vms/{vmId}/sessions` with `"front":"native"` answer a `.rdp` file, its name, label, expiry, end
  time and, for a console with a temporary account, the account and a one-time password (written once, then zeroed). Step-up is
  required; an API key is refused (the token is bound to the web session). `Cache-Control: no-store`.
* **The token.** `ergw1_` + 43 base64url characters from 32 `crypto/rand` bytes; only its SHA-256 is stored; valid
  `rdgw.token_seconds` (120; 30 to 600); one statement spends it. It is in no log, audit row, error or job. 6 downloads a minute
  per person (`rate_limited`, 429).
* **The broker** (`hyperv/relay/native_broker.go`): `Armed(AddrKey)`, `Redeem(ctx, token, addr, clientName)` and the session's
  `ID`, `Auth`, `Attach`, `Close`, with the ADR's names. Every failure is a `*Denied{Reason}` with a code of
  `hvaccess.GatewayDenials`, is audited as `rdgw.tunnel_denied` with the session, and closes the session.
* **Routes.** Device RDP list/end, availability (the dialog's disabled-choice reasons), platform settings
  (`/api/v1/remote-desktop-app/settings`) and organization settings (`/api/v1/organizations/{org}/remote-desktop-app/settings`).
* **Jobs.** `modules.Remote` catalog entries `remote.rdp_relay_open` and `remote.rdp_relay_close` (`winmod/remote`); `relayJobs`
  picks the action by name; the result hook accepts both modules; `stopRelay` picks by kind.
* **Relay without MeshCentral.** The relay is now built with no saved-credential service (remote access off) and its routes
  are registered outside the MeshCentral block, so a native console works with MeshCentral off. An open that names a saved
  credential is refused then.
* **Removed (ADR-0104 decision 5).** `GET .../console.rdp`, `ConsoleRDPFile`, `rdpfile.go`, its golden files and tests. The file
  builder is `native_file.go` (unsigned; G4b replaces it with the signing builder behind `FileBuilder`).
* **Audit.** Per download `remote.rdp_native_open` (device) or the relay's open row with `front: native`; per redeem
  `rdgw.tunnel_open`; refusals `remote.rdp_native_denied` / the relay's denied rows; `rdgw.tunnel_denied`;
  `rdgw.unknown_token` (one row per client key per 10 minutes); `AuditLockout` for the gateway to call. Not in the contract (local
  names): `remote.rdp_native_end`, `rdgw.settings_changed`, `remote.rdp_native_settings_changed`.
* The agent's stream token for a native row is valid 45 s from `agent_issued_at`. A pending native row is reaped at token
  expiry + 30 s with `not_connected` (the browser's 30 s no longer applies to it).

## Departures and things G2, G3 and G4b must know

* **Types.** The relay cannot import `rdgw`, so `relay` has its own `AddrKey`, `Denied` and `Conn`, and `Redeem` returns
  `*NativeSession`. G4b adds a thin adapter (map `*Denied` to `rdgw.Denied`, `AddrKey` by `string`).
* **No `Front` interface yet.** `Attach` joins the client to the agent's stream with `net.Pipe`, reusing the existing
  `serveAgent` and `toAgent` unchanged (the server end is set as the session's `raw`). G2 replaces this with `Front`.
* **Not built here, G2's:** `watch` is not started for a native session, so rights every 5 minutes, `feature_off` within 30 s, the
  hard end, `client_lost` (180 s) and `slow_viewer` do not run yet. Idle is never checked for native rows, by design.
* **`rdgw.tunnel_open`** is written at Redeem with the client address, name and the address mismatch; the requested name and port
  are written to the row at `Attach` (not repeated in the audit row).
* **`used`** is told from `unknown` by a small in-memory list of spent token hashes (the hash column is NULL once redeemed); after a
  server restart a spent token is `unknown`.
* **A8 return.** The account is made at the download: the relay job is pushed then (not at channel create), the agent's account
  frame is taken out of the held credentials and returned once, and the server pings the agent until the tunnel attaches. The
  agent's dial to VMMS therefore waits up to the token's lifetime for the client's blob; whether VMMS tolerates that is a G8
  proof. When the host cannot make the account the answer is the refusal (for example `account_dc`) and the dialog offers a host
  account.
* **Clipboard.** Guest and device RDP use the organization's existing `guest_rdp_clipboard` setting (default off); a console
  never has one.
* **Gateway name.** `nativeGateway` in `app/hypervrelay.go` is the primary console name, or `gateway_name_missing` / `ip_only`;
  G4b replaces it with the trusted-name logic.
* Lockout counting (10 failures per 10 minutes) and per-key limits belong to the gateway (G3); the broker supplies the denials and
  `AuditLockout`.

## Proven where

Only in tests: real PostgreSQL integration tests (`native_integration_test.go`, `relay_native_integration_test.go`) with fake agents;
unit tests for `rdgwapi`. Nothing was run against a real `mstsc`, agent or host.

## Agreed with G3 (`feat/rdgw-protocol`, read 2026-12-08)

* `Redeem` is called at tunnel auth with the client name; the signature and single-use spend match. `Conn`: the gateway writes the
  client's bytes and reads the target's, which is how the pipe's client end behaves; the doc comment now says so.
* Lockout counts only `malformed`, `unknown`, `expired`, `used`; the broker's denials use those codes for exactly those cases.
* G4b: the broker already writes the aggregated `rdgw.unknown_token` row; do not also wire G3's `Observer` for it. `AuditLockout`
  is for the Observer's lockout. The file carries `authentication level:i:0` from the contract (`FileAuthenticationLevel`).
