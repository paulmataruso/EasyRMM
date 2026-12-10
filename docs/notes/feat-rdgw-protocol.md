# feat/rdgw-protocol (G3: the gateway protocol, `server/internal/rdgw`)

## What changed (for the changelog)
* New package `server/internal/rdgw`: the server side of the RD Gateway protocol ([MS-TSGU], WebSocket transport, PAA cookie) as
  far as `mstsc` and FreeRDP need it. No database, no RDP parsing. It implements ADR-0107's interfaces: `Broker` (`Armed`,
  `Redeem`), `Session` (`ID`, `Auth`, `Attach`, `Close`), `Conn`, `Denied`.
* `codec.go`: one codec for every packet the subset uses, with a bound on every length before anything is allocated; client
  text is cleaned (Unicode Cc and Cf stripped) and bounded; `TokenFromCookie` accepts only the token's exact form.
* `machine.go`: the state machine (`upgraded`, `handshaken`, `tunnel`, `authorized`, `open`, `closing`), pure and fuzzable.
* `gateway.go`: `ServeHTTP` (the exact path, `RDG_OUT_DATA` or `GET`, upgrade, no `Origin`, 404 with no body for everything
  else and while unarmed), the connection loop, the stream to the relay (DATA chunks of at most 65,535 bytes; a 65,536-byte
  agent frame is split), timeouts (10 s to a redeemed token, 180 s of silence, a write deadline), and the denial-to-HRESULT
  mapping (`DenialCode`).
* `limiter.go`: arming key (`AddrKey`, IPv4 or IPv6 /64), 4 at once and 20 a minute (burst 10) per key, 200 on the server
  (503, with a notice after 3 hits in 10 minutes), the lockout after 10 failed redemptions (never for a key that redeemed in
  the last hour), aggregated unknown-token reports. `Observer` carries these to the audit; G4b wires it.
* Tests: unit, replay of the spike's captures (M-1, M-3, M-6e, F-1, F-2) with a fresh token spliced in, a test for each misuse
  row of plan 12.2 that is the gateway's, limits, and four fuzz targets.

## Specification check (the E_PROXY and error values)
Read on 2026-12-08 from [MS-TSGU] 2.2.6.1 "Common Return Codes". Every value in `contract.json` matches; no contract change.
`TestEProxyValuesAgainstSpec` pins them. The packet types, flags and capability bits match 2.2.5.3.x. The wire layouts are
2.2.10.x (cited in `codec.go`). Mapping used: `malformed` -> E_PROXY_COOKIE_BADPACKET (0x800759F7); token and sign-in
denials -> E_PROXY_COOKIE_AUTHENTICATION_ACCESS_DENIED (0x800759F8); `rights_removed`, `device_moved`,
`capability_missing` -> E_PROXY_RAP_ACCESSDENIED (0x800759DA); out-of-order or unsupported packets ->
HRESULT_CODE(E_PROXY_NOTSUPPORTED) (0x59E8); a handshake or tunnel create with no PAA ->
E_PROXY_UNSUPPORTED_AUTHENTICATION_METHOD (0x800759F9); the agent stream failing to open -> HRESULT_CODE(E_PROXY_TS_CONNECTFAILED)
(0x59DD); anything else -> E_PROXY_INTERNALERROR (0x800759D8). When the target stream ends the close status is 0, or
ERROR_BAD_ARGUMENTS (0xA0, "the target unexpectedly closes the connection") on a read error.
The spec's section 3.7.5.2 says `fieldsPresent` is 2 for a PAA cookie; section 2.2.5.3.6 and every real client (mstsc in the
captures, FreeRDP) use 0x1, which is what the gateway requires.

## Departures from the plan and the ADR
* The token is spent at tunnel auth, not tunnel create: `Broker.Redeem` takes the client name, which only tunnel auth carries.
  The cookie's form is checked at tunnel create.
* Wire limit for the client name is 256 UTF-16 units (64 characters kept), not 64: a long FQDN must not fail a real client.
* Unknown capability bits are ignored; undefined bits in the flags fields are refused.
* Pre-open read limit 4 KiB also covers channel create (about eight maximum-length names).
* Per-key refusal 429, server cap 503.
* `CLOSE_CHANNEL_RESPONSE` is 12 bytes as in the specification; the stock gateway's 20 bytes are not copied.
* Only guesses count toward the lockout (`malformed`, `unknown`, `expired`, `used`); a valid token refused later (revoked
  sign-in, removed rights) does not.
* The interface's `Conn` is read as: the gateway writes what the client sent and reads what the relay has for the client.

## Needs from the other packages
* G4b: call `rdgw.New`, mount `ServeHTTP` on the exact path before `moves.RedirectFor`, answer `IsRefusedPath` paths with 404
  (`KDCProxyStatus`, `RPCStatus`), pass the real client address through `Config.ClientAddr`, implement `Observer` (audit
  `rdgw.lockout`, `rdgw.unknown_token`, the health notice).
* G2/G4a: `Session.Close` is called once for a redeemed session, with a close reason of the contract.

## Proven where
* Local tests with the race detector; replay of the real captures. Nothing proven against a live `mstsc` by this package.

## Not done
* Fuzz corpus beyond the local runs (the CI schedule is G7's).
