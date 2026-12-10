# feat/rdgw-server (G4a): the Remote Desktop app's server side

Base: `feat/rdgw-adr` (G0), with `feat/hyperv-console-oneclick` (A8), `fix/hyperv-relay-keepalive` and `feat/rdgw-relay` (G2)
merged. The relay's lifecycle (front interface, `OpenNative`, `RedeemNative`, `NativeSession.Attach`, verdicts, reaper) is G2's;
this branch is the layer above it.

## What changed (for the changelog)

* **The download.** `POST /api/v1/devices/{id}/remote-desktop-app` (package `httpapi/rdgwapi`, registered with MeshCentral off) and
  `POST /api/v1/hyperv/hosts/{id}/vms/{vmId}/sessions` with `"front":"native"` answer a `.rdp` file, its name, label, expiry, end
  time and, for a console with a temporary account, the account and a one-time password (written once, then zeroed). Step-up is
  required; an API key is refused; the token is bound to the caller's live web session. `Cache-Control: no-store`.
* **The token.** `ergw1_` + 43 base64url characters from 32 `crypto/rand` bytes; only its SHA-256 is stored; valid
  `rdgw.token_seconds` (120; 30 to 600); one statement spends it (G2's `RedeemNative`). It is in no log, audit row, error or job.
  6 downloads a minute per person (`rate_limited`, 429).
* **The broker** (`relay/native_broker.go`): `Armed(AddrKey)`, `Redeem(ctx, token, addr, clientName)` and the session's `ID`,
  `Auth`, `Attach`, `Close`, with the ADR's names, over G2's types (`*NativeDenied` is the one error). `Redeem` is called at tunnel
  auth. `used` is told from `unknown` by a small in-memory list of spent hashes; unknown tokens are one aggregated
  `rdgw.unknown_token` row per client key per 10 minutes; `AuditLockout` is for the gateway's lockout.
* **Routes.** Device RDP list/end, availability (the dialog's disabled-choice reasons), platform settings
  (`/api/v1/remote-desktop-app/settings`) and organization settings (`/api/v1/organizations/{org}/remote-desktop-app/settings`).
* **Jobs.** `modules.Remote` catalog entries `remote.rdp_relay_open`/`_close` (`winmod/remote`, floor 85 added).
* **Relay without MeshCentral.** The relay is built with no saved-credential service when remote access is off, and its routes
  are registered outside the MeshCentral block, so a native console works with MeshCentral off.
* **Removed (ADR-0104 decision 5).** `GET .../console.rdp`, `ConsoleRDPFile`, `rdpfile.go`, goldens and tests. The unsigned file
  builder is `native_file.go` (G4b replaces it behind `FileBuilder`).
* **A8.** The account is made at the download: the console's relay job is pushed then, the agent's account frame is taken out of
  the held credentials and returned once, and the server pings the agent until the tunnel attaches (the channel create then pushes
  nothing: a small change in G2's `Attach`). `NativeInput.Temporary` sets the row's credential mode. Whether VMMS tolerates the
  agent's idle dial for up to the token's lifetime is a G8 proof. When the host cannot make the account the answer is the refusal
  (`account_dc`, ...) and the dialog offers a host account.

## Notes for the others

* G4b: the gateway's `Observer` must not also write `rdgw.unknown_token` (the broker does). Adapt `*NativeDenied` to
  `rdgw.Denied` and `AddrKey` by string. `nativeGateway` in `app/hypervrelay.go` is the primary name or `gateway_name_missing` /
  `ip_only`; replace it with the trusted-name logic.
* Clipboard: guest and device RDP use the organization's `guest_rdp_clipboard` (default off); a console never has one.
* The download's gateway-name refusal is not audited (it is the server's state, not a person's refusal).
* Not in the contract (local audit names): `remote.rdp_native_end`, `rdgw.settings_changed`, `remote.rdp_native_settings_changed`.

## Test flakes found

* `TestEveryEndOfATemporaryAccountSessionTellsTheAgent/the_server_stops` (and the sibling ends): the agent's WebSocket dial returns
  when the handshake finishes, before the server's handler stores the stream on the session, so an end right after the test's
  `ready` frame could find no stream to tell. The test now waits for the server to handle the ready frame (`agentReady`) before
  it ends the session. Run with `-race -count=3` clean.
* `TestNativeDeviceRDP` (G2's) failed once ("capability gone: empty") in a full run and passes alone and in order; not
  reproduced; likely the watch goroutine ending the session first. Left for G2.

## Proven where

Only in tests: real PostgreSQL integration tests (`native_integration_test.go`, `relay_native_integration_test.go`) with fake agents;
unit tests for `rdgwapi` and `winmod/remote`. Nothing was run against a real `mstsc`, agent or host.

## Second flake, fixed in G2's code

`TestNativeVerdicts` and `TestNativeDeviceRDP` (G2's) returned an empty verdict in two full CI runs. Cause: the agent-lost check
(`pingAgent`, the pong stamps) compared real pong times with `s.now()`, the service clock that those tests move by an hour; a
ping goroutine that checked after the clock jump ended the session as `agent_lost`, and every later verdict then read a closed
session as "nothing to end". Liveness is real elapsed time, so the stamps and the check now use `time.Now()`; the service clock
stays for the database windows and the idle and hard limits. G2 should take this change (`agent.go`, `live.go`).
