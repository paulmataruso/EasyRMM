# ADR-0107: Opening a remote desktop in the operator's own Remote Desktop app

* Status: Accepted and built (1.0.0-rc.36), shipped as a secondary menu item beside the in-browser sessions. The wave-0 spike
  answered the three go/no-go gates (token, blob, HTTP/2) with GO, on real `mstsc` (Windows 11 build 26300, `mstsc.exe`
  10.0.26100.8875), FreeRDP 3 and a stock gateway. The contract is in `internal/hvaccess/contract.json`.
* Asked for by the owner (2026-12-07), verbatim: *"Why is there no RDP Relay? I was exspecting to download and RDP file,
  that would connect to the EasyRMM server, and then EasyRMM would relay it via the agent for RDP. Its pointless to offer
  a local RDP connectoin, as almost all agents are going to be off-net"*. Everything else here is *decided in review*.
* Builds on: ADR-0104 (the relay, the console and guest kinds, A8's temporary host account), ADR-0026 (RDP sessions),
  ADR-0022 (gateway relay restrictions), ADR-0073 (winmod actions), ADR-0079 (saved RDP credentials), ADR-0007 (audit),
  ADR-0055 (Let's Encrypt in one step), ADR-0095 section C.
* **Amends ADR-0104:** decision 5 (the direct `.rdp` file to the host's LAN address) is replaced; the relay gains a native
  front end and a lifecycle per front end; the relay's checks become per kind.
* **Amends ADR-0026:** installed Windows devices gain a native path. The browser path stays, unchanged.
* **Does not weaken ADR-0022:** MeshCentral's TCP routing stays refused; the native path never uses MeshCentral.

## Context

* Off-net, ADR-0104's direct `.rdp` file cannot connect: it points `mstsc` at the host's LAN address on port 2179. The
  browser console and guest RDP work off-net, but an operator who wants their own Remote Desktop app (a saved
  configuration, a second monitor, the local clipboard and keyboard) has no way in. Installed devices have only
  MeshCentral's browser RDP.
* The Remote Desktop client has one way to reach a target through a server it does not trust to see the traffic: an
  **RD Gateway** ([MS-TSGU]) over HTTPS on port 443. The `.rdp` file names the gateway and carries an access token (the
  PAA cookie); the gateway decides what the token means.
* The EasyRMM agent already holds an outbound, guarded byte pipe to the host's console service and to one proven guest
  address (`agent/hvrelay`). It has no pipe to a device's own Remote Desktop port.

What the spike proved on a real client (all in the spike note; the packages' fixtures are its captures):

* **Gate T, GO.** `mstsc` in token mode sends `RDG-Auth-Scheme: PAA` on the upgrade and the token, as UTF-16LE, in the
  tunnel create. It never asks for a gateway credential.
* **Gate B, GO.** The Hyper-V pre-connection blob reaches port 2179 through the gateway, with CredSSP and a Windows account,
  in `mstsc` and in FreeRDP. The blob is the first DATA frame; with `negotiate security layer:i:0` the second is a TLS
  ClientHello with no X.224 request.
* **Gate H, GO, one name.** `mstsc`'s gateway connection is a TLS 1.2 hello with **no ALPN at all**, so the edge may offer
  `h2,http/1.1` on the console's name. A second, separate connection to the same name carries `POST /KdcProxy` (ALPN
  `h2`) when the target logon is domain style; `mstsc` ignores a 404 and the session opens.
* **WebSocket only.** One MS-TSGU packet per binary WebSocket message, no `Origin`, no subprotocol, no `Authorization`.
  When the upgrade is refused `mstsc` falls back to RPC over HTTP (`/rpc/rpcproxy.dll`); we do not serve it.
* **A second tunnel with the same token.** When the target-certificate prompt shows, `mstsc` closes the first tunnel and
  opens a second carrying the identical token bytes. Single use (version 1; see "Reconnect") was therefore safe only with `authentication level:i:0`,
  which D-G17 already sets (no prompt, one tunnel).
* **Signing.** A signed file works; ECDSA P-256 is accepted, so no RSA certificate is needed. A signed file whose `pcb` line
  is outside the signed scope is **refused as corrupt**. `gatewayaccesstoken` and `username` may stay outside the scope.
  A changed scoped line makes the file read as unsigned. Level 0 still refuses an untrusted gateway certificate.
* **Keepalive.** `mstsc` sends a TSGU KEEPALIVE (type 0xD) and a WebSocket pong, empty, once a minute.
* **Every gateway failure looks the same.** Bad token, wrong host and a cut connection all show `0x3000008` ("There was a
  problem connecting to the remote resource"). The console and the audit must say why.

Not proven by the spike (each has a named proof in G5 or G8): `mstsc` to an installed device or to HV1's own 3389;
loopback RDP from the agent with NLA; a public CA chain or a serverAuth-only certificate as the signer; the RSA gateway
certificate; a Windows 10 or older `mstsc`; the Windows App on macOS; whether a wrong target password opens a third tunnel.

## Decision

1. **A gateway on the server.** The server speaks the MS-TSGU subset (WebSocket transport, PAA cookie, one tunnel and one
   channel per connection) at `/remoteDesktopGateway/`, on the console's primary name, **armed only while a native token is
   outstanding**. Unarmed, it gives the same 404 as any unknown path, before any upgrade. Written in Go from the spec
   (`server/internal/rdgw`), with strict limits and fuzzing. No RDP parsing and no guacd on this front.
2. **A token in a signed `.rdp` file names one target,** for one session at a time (decision 6). The token picks the target; the client's resource
   names and port are parsed, bounded, cleaned, recorded and never used.
3. **One download, three targets:** a VM's console, a VM's guest RDP (ADR-0104's address rules unchanged) and an installed
   Windows device's own RDP.
4. **Device RDP has its own native actions outside the Hyper-V module:** `remote.rdp_relay_open` and
   `remote.rdp_relay_close` on the same `hvrelay.Manager`, capability `native.rdp_relay.v1`, permission
   `device.remote_desktop`. Their winmod module is `remote`, a non-role module with no toggle (decision 8).
5. **The same permissions and step-up as the browser path**, checked at download, again at tunnel open and every 5 minutes.
6. **One tunnel at a time, and a reconnect only after a lost connection** (amended 2026-12-22; version 1 was strictly single
   use). The rules are in section "Reconnect" below. The file says `autoreconnection enabled:i:1`, except for a console with a
   temporary account (`i:0`).
7. **One entry in the console, "Remote Desktop",** with two choices (in the browser, ADR-0026; in the Remote Desktop app),
   each enabled or disabled with its own reason.
8. **The jobs service's no-module form (G0's choice).** `modules.Remote` ("remote") is a *non-role module*, as BitLocker
   and NTP are: it is known to the action catalog, it is **not in `modules.Catalog`**, so it has no toggle, never appears on
   the module settings page, and the settings API refuses it. `Gate.Allowed` then answers with the development scope
   alone (no settings row means on). This keeps the one jobs path (permission, step-up, quick lane, secret sealing of the
   token, audit) and needs no empty module name and no direct native push. A unit test in `modules` pins it.
9. **Credentials.** Device and guest RDP: the operator types the target's account. VM console with A8: the account name is
   in the file and the one-time password is shown once in the dialog (never in the file). The organization setting
   `native_console_password` turns that display off.
10. **A label per target, never a real name:** `<hostname>-<first 8 hex of the device or VM ID>` (letters, digits, dashes,
    at most 63) in `full address`, and **`authentication level:i:0`**: the label can never match the target's certificate,
    so level 2 would warn every time and teach operators to click through. The path is authenticated by EasyRMM (the
    gateway's trusted certificate, the agent's channel, a loopback or layer-2-proven address); the spike showed level 0
    still refuses an untrusted gateway certificate.
11. **Redirection:** the console asks for none and sends `DISABLE_ALL`; device and guest RDP turn drives, printers, ports
    and PnP off; the clipboard follows the organization's setting, in the file and in `redirFlags`. The client enforces it.
12. **Every file is signed** with the gateway name's certificate (ECDSA is accepted; no RSA certificate). The thumbprint
    changes at each renewal, so trusting the publisher by policy is not supported in version 1. If signing with the
    serverAuth certificate does not work on a real client (not proven: the spike's signer carried the code-signing EKU),
    G4b falls back to unsigned files and says so in the dialog.
13. **No renames:** the relay's package, table and agent package keep their names; this ADR records that they now cover
    device RDP.

## Reconnect

Strict single use ended a session for good at any network glitch: on 2026-12-22 a Hyper-V VM's tunnel ended `client_lost`
after 9 seconds, `mstsc` reconnected with the same token, got the unarmed `404` and showed "could not connect"
(`0x80190194` in its log).

* **Which ends allow it:** `client_lost`, `slow_viewer` and `agent_lost` (`native.reconnectCloseReasons`). Every other close
  reason is deliberate or a refusal and spends the token, `client_closed` and `agent_stream_closed` included.
  `client_closed` is a CLOSE_CHANNEL packet, a WebSocket close frame, or the connection shut in good order (FreeRDP closed
  by a signal sends neither packet nor frame, so a bare TCP close cannot be told from a person closing the app). A network
  failure shows as a reset or silence, which is `client_lost`. The cost: a proxy that shuts a connection in good order spends
  the file.
* **One live tunnel per token.** A second use while a tunnel is live pings that tunnel's client (WebSocket ping, 5 seconds).
  An answer refuses the newcomer; no answer ends the old tunnel as `client_lost` first. Without the probe a silently dead
  connection would hold the token for the 180 seconds of the client-lost rule, longer than `mstsc` keeps trying.
* **Window: 180 seconds from the tunnel's end.** `mstsc`'s automatic reconnection makes at most 20 attempts at 5-second
  intervals (Microsoft's "Automatic reconnection" policy text), about 100 seconds plus the time each attempt takes to fail.
  180 seconds covers that and a person opening the same file again, and equals the client-lost limit.
* **Cap: 10 reconnects per token.** The `mstsc` figure counts attempts in one outage; this counts tunnels admitted. Ten
  separate outages in one session is past a usable link, and the cap bounds the jobs and agent streams one file can cause.
* **Lifetime and authorization unchanged.** The token's 120 seconds still bound the first use. A reconnect is bounded by the
  window and by the session's longest time counted from the first connect. Everything a redemption checks is checked again
  (web session, user, feature switches, same address, rights including a linked guest's, organization, capability), and also
  the target: the module, the VM in the inventory and running with no operation on it, the guest address still the VM's, and
  the session limits. A refusal spends the token.
* **Each reconnect is a session of its own:** a new row, a new `relay_open` with a new agent token, the channel create and
  close of any session, and audit rows `rdgw.tunnel_reconnect` (with the previous session, its end and the count) or
  `rdgw.tunnel_denied`. A later download of the same console by the same web session spends the older token.
* **In memory** (`rdgw.Tickets`), like the live sessions: a restart ends both. The token's hash is not put back in the row.
* **Arming** now includes tokens with a live tunnel or one lost within the window, so the gateway answers them.
* **A console with a temporary account does not reconnect:** A8's account is deleted when its session ends, so the app could
  not sign in again. Keeping the account through the window would lengthen how long it exists and is not done.

The address the client connected from (`client_address`, resolved through the trusted proxies as the HTTP log's
`client_ip` is) and `address_mismatch` are in the sessions list and the session's audit rows.

Not proven on a real client: that `mstsc` reconnects through the gateway with the same token after a drop and within these
bounds, that it answers the ping, and that closing its window sends a close frame or CLOSE_CHANNEL.

## The contract

`internal/hvaccess/contract.json` (section `native`, plus the added enum values, columns, refusals and close reasons) is the
one source. `gen.sh` writes `contract_gen.go`, `contract.gen.ts`, `native.gen.ts` and `refusals.ts`; a package imports the
generated names and never repeats a number. It holds: the gateway path, the token's form (`ergw1_` + 43 base64url
characters, 49 in all), every packet type, flag, capability bit, `redirFlags` value and `E_PROXY_*` HRESULT, the limits of
section "Limits" below, the `device_rdp` kind, the two actions and their parameters, the golden
`testdata/relay_open_device_rdp.json`, the refusals (`rdp_off`, `native_off`, `gateway_off`, `gateway_name_missing`,
`ip_only`), the close reasons (`client_closed`, `client_lost`, `not_connected`, `rights_removed`, `feature_off`), the
gateway's denial reasons with a sentence each, the audit names and the fixed values of the `.rdp` file.

The `E_PROXY` values were copied from rdpgw's `errors.go`, which is interop-tested with `mstsc`; **G3 checks each against
the [MS-TSGU] text before it sends one** and fixes the contract if one differs.

Data: `server/migrations/00210_rdp_gateway.sql`  adds `device_rdp` to `kind` and `purpose`,
makes `vm_id` NULL for that kind only, and adds to `hyperv_relay_sessions`: `front`, `gateway_token_hash` (a partial
unique index; NULL once redeemed), `gateway_expires_at`, `gateway_redeemed_at`, `agent_issued_at`, `download_address`,
`client_address`, `address_mismatch`, `client_name`, `requested_name` and `requested_port`. A native row has no ticket
(CHECK). `rdp_org_settings` gains `native_enabled` (true), `native_same_address` (false) and `native_console_password`
(true). The platform settings `rdgw.enabled` (true) and `rdgw.token_seconds` (default 120, allowed 30 to 600) are G4a's.
*Departure from the plan's column names:* `gateway_token_expires_at` and `agent_token_issued_at` are
`gateway_expires_at` and `agent_issued_at`, because the relay's column test refuses any column whose name holds "token"
and does not end in `_hash`.

## The interfaces (each package implements its side; names are binding)

**Edge to gateway (G3 owns `server/internal/rdgw`; G4b wires it).**

```go
// package rdgw. No database. The server's implementation is in hyperv/relay (the native front end).
type Broker interface {
    // Armed says whether a native token is outstanding that this client key may use (the count of unexpired pending native
    // rows, and, for an organization that asks for the same address, their download keys). False means a 404 before upgrade.
    Armed(key AddrKey) bool
    // Redeem is the one statement of section "Redeeming" below plus the checks after it. A failure is a *Denied.
    Redeem(ctx context.Context, token string, addr netip.Addr, clientName string) (Session, error)
}

type Session interface {
    ID() uuid.UUID
    // Auth answers tunnel auth: the redirFlags and the idle timeout, from the organization's settings.
    Auth(ctx context.Context) (redirFlags uint32, idleTimeoutMinutes uint32, err error)
    // Attach runs at channel create: it records the client's requested name and port (cleaned) and ignores them, re-checks
    // rights, sets agent_issued_at, pushes the job for the session's kind, waits at most NativeLimitAgentStreamWaitSeconds
    // for the agent's stream, and returns the client side of the joined pipe.
    Attach(ctx context.Context, requestedName string, requestedPort uint16) (Conn, error)
    // Close ends the session with a close reason of the contract and writes the audit row. Safe to call twice.
    Close(reason string, bytesIn, bytesOut int64)
}

// Conn is the pipe: bytes the client sends are read, bytes for the client are written (in chunks of at most
// NativeLimitDataChunkBytes). The write deadline is how the gateway catches a client that stops reading.
type Conn interface {
    io.ReadWriteCloser
    SetWriteDeadline(time.Time) error
}

// Denied is the one error of Redeem and Attach. Reason is a code of hvaccess.GatewayDenials; the gateway answers the client
// with the HRESULT of the table below and the broker has already audited it (rdgw.tunnel_denied).
type Denied struct{ Reason string }
```

**Relay front (G2 owns `hyperv/relay`; G4a feeds it).** One interface replaces the guacd-specific `raw` and `rawReady` of
`live`:

```go
// package relay.
type Front interface {
    // Ready is closed when the client side is attached (guacd's raw connection, or the gateway's Conn).
    Ready() <-chan struct{}
    Conn() Conn          // valid after Ready
    // Kind is "browser" or "native"; the lifecycle rules of the table below key on it.
    Kind() string
}
```

The browser front is today's guacd accept path, unchanged in behaviour. The native front's `Conn` is the `rdgw.Conn` of
`Attach`. The lifecycle differences are in section "Lifecycle" below and are G2's, each with a fake-clock test.

**Agent (G5).** `hvrelay` registers `remote.rdp_relay_open` and `remote.rdp_relay_close`. `validate` gets a device-RDP branch
that takes `sessionId`, `streamUrl` and `token` and **refuses any VM ID, address or port**. At open the agent reads
`HKLM\SYSTEM\CurrentControlSet\Control\Terminal Server\WinStations\RDP-Tcp\PortNumber` and `fDenyTSConnections`, refuses with
`rdp_off` if Remote Desktop is off or nothing listens on loopback, and dials `127.0.0.1:<port>` through `dialLiteral`. First
bytes: from the client TPKT `03 00`, a PCB is refused; from the target TPKT. Results use `RDPRelayOpenResult`
(`ok`, `code`, `port`).

**Server (G4a).** `rdgwapi` is registered whether or not MeshCentral is on (the Hyper-V relay's routes stay inside
`if d.Remote != nil`). The catalog entries of the two actions use `Module: modules.Remote`, `Native`, `Quick`,
permission `device.remote_desktop`, platform windows, parameters as in the contract. `relayJobs.Start` picks the action by
session kind; the result hook accepts both the Hyper-V and the device RDP actions (`ev.Action.Module` of `hyperv` or
`remote`).

## Gateway rules (G3, with the edge wiring in G4b)

* **Edge:** one case in `app.go` `Handler` **before `moves.RedirectFor`** (`mstsc` cannot follow a 308), matching the exact
  path on `moves.PrimaryName` only, never on MeshCentral's names. HTTP/1.1, method `RDG_OUT_DATA` (or `GET`), `Upgrade:
  websocket`, version 13, **no `Origin`**. The method is rewritten to GET; no compression, no subprotocol. **`/KdcProxy`
  on that name and `/rpc/` get 404 at once** (never a hang, never the console's HTML).
* **Handshake:** answer extended authentication PAA only. Tunnel create must carry the PAA flag; the cookie is UTF-16LE with a
  length prefix; the text must match the token's form exactly or it is `malformed` with no database work.
* **Redeeming:** one `UPDATE ... SET gateway_token_hash = NULL, gateway_redeemed_at = now(), client_address = $ip WHERE
  gateway_token_hash = $hash AND state = 'pending' AND front = 'native' AND gateway_expires_at > now() RETURNING ...`. A used
  token matches nothing: access denied. Then, in Go: user enabled; web session neither revoked nor past its absolute
  expiry; the address key matches the download's when the organization asks; the rights rebuilt as an `access.Caller`; the
  device in the organization; the capability present. Any failure closes the row with its reason and writes an audit row.
* **Reading:** the WebSocket read limit is `NativeLimitReadLimitBeforeAuthBytes` (4 KiB) after `Accept` and
  `NativeLimitReadLimitOpenBytes` after `open`. Read as a stream; the codec enforces every size, so a packet may span frames
  and a frame may hold several (`mstsc` sends one per frame; the codec does not rely on it). Time from upgrade to a redeemed
  token: 10 s.
* **Writing:** data in chunks of at most `NativeLimitClientDataChunkBytes` (4086), whatever the agent's frame size (up to
  65,536). A DATA packet is one WebSocket message; `cbDataLen` would allow 65,535 bytes, which FreeRDP takes and `mstsc`
  appears not to. 4086 is what rdpgw sends. What the gateway accepts from a client stays 65,535.
* **Logging:** one line when a tunnel ends (`rdgw: tunnel ended`): the reason, errors, the client's close frame, packet and
  byte counts and the last write. Never a token, cookie, name or payload.
* **Keepalive:** accept KEEPALIVE and WebSocket pong at any time and reset the idle clock with any frame. The client is
  lost after `NativeLimitClientLostSeconds` (180) with no frame, three of `mstsc`'s once-a-minute keepalives.
* **Flags and text:** accept every flag the spec defines; refuse undefined bits, wrong lengths and trailing bytes; strip
  Unicode Cc and Cf from client text (client name up to 64, resource name up to 256) before storage, audit or display.
* **State machine:** `upgraded` -> `handshaken` -> `tunnel` -> `authorized` -> `open` -> `closing`; anything else is a close
  if the state allows one, then a disconnect, and is counted.
* **Arming and budget:** unarmed (see "Reconnect"), 404 before upgrade. Per client key (IPv4 address or IPv6 /64): 4 at once, 20 a minute with
  a burst of 10; 200 at once on the server (503 before the upgrade at the cap, and a health notice when that happens 3 times
  in 10 minutes); 10 failed redemptions per 10 minutes lock the key out with 404 for 10 minutes, never a key that redeemed in
  the last hour, each lockout audited once (`rdgw.lockout`); unknown tokens give one aggregated audit row per key per 10
  minutes (`rdgw.unknown_token`).
* **Fuzzing:** the codec, the state machine (sequences) and the cookie decoder, seeded from the spike's captures
  (`server/internal/rdgw/testdata/captures/`); a replay test splices a fresh token into the `mstsc` capture.

## The file

Fixed keys; values checked (no CR, LF or NUL); never a password. One builder for three kinds. Golden tests for each kind.

```
full address:s:<label>                 server port:i:<3389 | 2179>   (informational; the gateway ignores it)
gatewayhostname:s:<primary name>       gatewayusagemethod:i:1   gatewayprofileusagemethod:i:1   gatewaycredentialssource:i:5
gatewayaccesstoken:s:<token>           promptcredentialonce:i:0   authentication level:i:0   prompt for credentials:i:1
autoreconnection enabled:i:0           redirectclipboard:i:<0|1>  redirectprinters:i:0  redirectcomports:i:0
redirectsmartcards:i:0                 drivestoredirect:s:
username:s:<console with A8 only>      console only: pcb:s:<VM ID>   negotiate security layer:i:0
signscope:s:...  signature:s:...       (ECDSA P-256, CMS over the scope, the rdpsign layout)
```

The signed scope **must include** `Full Address`, `Alternate Full Address`, `Server Port`, `Negotiate Security Layer`, `PCB`
and the gateway lines; it **may exclude** `GatewayAccessToken` and `UserName` (spike M-5). The file name is
`<label>-<yyyymmdd-hhmm>.rdp`. `full address:s:label:port` also works; we write the label only.

## Lifecycle (G2; a fake-clock test for each row)

| Rule | Browser front | Native front |
|---|---|---|
| Pending row reaped | 45 s after `created_at` | token expiry + 30 s, reason `not_connected`; A8's account deleted |
| Agent stream token valid | 45 s from `created_at` | 45 s from `agent_issued_at` (set at channel create) |
| guacd check at open | yes | no |
| `relay_open` pushed | at open | at channel create |
| Idle | browser input | not checked by the server; `idleTimeout` is sent to the client |
| Kind checks | console and guest: VM in the inventory and running | same; **`device_rdp`: device in the organization, capability present** |
| Rights | every 5 minutes (and on role or membership change where the server announces it) -> `rights_removed` | same |
| Web session | revoked or past its absolute expiry -> `session_revoked`; the 2-hour idle expiry is **not** checked | same |
| `rdgw.enabled` or `native_enabled` off | n/a | open native sessions end within 30 s, `feature_off` |
| Client vanished / not reading | browser WebSocket / `slow_viewer` | `client_lost` after 180 s / `slow_viewer` by write deadline |
| Host or device moved | `EndForDevices` (by host) | same, **plus sessions whose VM links a moved guest device** |

## Permissions

| Action | Permission | Module or MeshCentral | Step-up |
|---|---|---|---|
| Native device RDP | `device.remote_desktop` at the device's site | neither; development scope checked | yes |
| Native console | `device.remote_desktop` at the host's site, `hyperv.console` (off for Technician), the same on a linked guest | Hyper-V module on | yes |
| Native guest RDP | `device.remote_desktop` at the host's site and on a linked guest | Hyper-V module on | yes |
| Tunnel open, every 5 minutes | the same rights again | | no |
| End | the session's owner or a manager | | no |

Everything the caller may not see answers 404. Matrix tests: Technician works for device RDP and is refused the console;
Hyper-V off gives device RDP working and the console 404; MeshCentral disabled leaves all native paths working; an
organization outside the development scope gets 404 for both.

## Security

* The token is 256 bits from `crypto/rand`, stored as a SHA-256 hash with a partial unique index, bound to the user, the
  web session, the session row and the target, **valid 120 s by default (30 to 600)**, never in a URL, a log, an audit row
  or an error. The download is `POST` with `Cache-Control: no-store`.
* **The same-address check** is an organization setting, off by default: the token is single use, short and behind step-up,
  and the browser and `mstsc` often leave by different paths. A mismatch is always recorded in `rdgw.tunnel_open` and
  shown in the sessions list as "from a different address".
* **Misuse, each a refusal and a test:** unknown, malformed, expired, used, two tunnels with one token at once, a second
  tunnel create after use, a token after its session ended; a revoked web session, a disabled user, rights removed between
  download and use and mid-session; a moved device or linked guest, a missing capability, `native_enabled` or
  `rdgw.enabled` off; a different address key; a request while unarmed; a tunnel create without the PAA flag; packets out of
  order, a second tunnel, a second channel. Channel names and a port that differ from the file are accepted, recorded and
  ignored; a test proves the agent was told the token's target.
* **Audit** (one row each, never a secret): `remote.rdp_native_open`, `remote.rdp_native_close`, `remote.rdp_native_denied`
  for device RDP; the relay's rows with `front = native` for VM sessions; `rdgw.tunnel_open`, `rdgw.tunnel_denied`,
  `rdgw.lockout`, `rdgw.unknown_token` for the gateway; A8's account made and removed. **Because every gateway failure
  shows `0x3000008` in `mstsc`, the denial reason is in the audit row and in the sessions list** (`GatewayDenials` in the
  contract).
* **The A8 password** (console only): returned once to the operator who opened the session (`hvaccess.Secret`, zeroed
  after the write), shown masked with Show and Copy, cleared on close and navigation, never cached or logged. The dialog
  says that Copy puts it in Windows clipboard history, asks the operator not to tick "Remember me", and shows "The
  password stops working when the session ends, at the latest HH:MM". The account can make network logons to the host
  until the session ends (for example SMB shares that Users can read); off-net it is reachable only through our gateway,
  which reaches only 2179 for that session. An unused pending console row is reaped at token expiry plus 30 s and the
  account deleted then. A8's one sentence changes from "passes it to guacd" to "passes it to guacd, or returns it once to
  the operator who opened a native console session", and A8's scrub test gains this path.

## Honest limits

* Windows `mstsc` is the supported client. The Mac is an owner proof (S-G3); its console is not promised.
* `gatewaycredentialssource:i:5` is used by Microsoft's client (`GatewayCredSourceCookie`), but the `.rdp` value is not on
  Learn; it works on the tested build.
* Redirection and idle limits are enforced by the client.
* **Operators see Windows' own warnings.** Once per Windows user: "You are opening an RDP file...", a box to tick. Every
  launch: a dialog with four unticked redirection boxes; for our signed file "Verify the publisher of this remote
  connection", publisher shown as the gateway name's certificate subject. The operations page lists the wording.
* **A wrong target password:** not proven whether `mstsc` then opens a third tunnel with the same token. If it does while
  the first is live, it is refused and the operator downloads a new file.
* Off-domain operators authenticate to the target with NTLM; NTLM-restricted domains fail on this path and on the browser
  paths. A KDC proxy is a follow-up. (`mstsc` asks our `/KdcProxy`, gets 404 and falls back to NTLM.)
* Device RDP arrives at the device from 127.0.0.1. That trips "RDP login from localhost" detections (Sigma, level high)
  and bypasses the device's inbound RDP firewall scoping, including EasyRMM's firewall policies. ADR-0026's MeshAgent
  path already does both. G5 checks EasyRMM's shipped log-detection policies for a rule it would trip.
* The token is a bearer value for its lifetime and, after a lost connection, for the reconnect window: whoever holds a
  copy of the file then can open a tunnel, and still needs the target's sign-in. A copy is useless once the session ended
  deliberately, or the expiry or window passed.
* The console sign-in's 2-hour idle expiry is **not** checked by the relay; only revocation and the absolute expiry are.
  This is on purpose, so nobody "fixes" it into ending native sessions.
* Internal-CA deployments: `mstsc` must trust the server's certificate. The dialog prefers "add a public name (Let's
  Encrypt)" and adds no new instruction to install the CA. IP-only deployments get a disabled button with that reason.
* TLS-offload proxies must pass `RDG_OUT_DATA` with the upgrade and must not cut a tunnel idle for under three minutes
  (the keepalive is 60 s; nginx's default 60 s `proxy_read_timeout` cuts it). A refused upgrade makes `mstsc` fall back
  to RPC over HTTP, which we do not serve.
* A fully compromised server can already run SYSTEM jobs on every device.

## Alternatives rejected

* A public TCP port per session, bound to the client's IP: a new port range, plain RDP on the internet, and IP binding
  breaks behind carrier NAT.
* MeshCentral Router: needs a program on the operator's computer and MeshCentral's routing, which ADR-0022 refuses.
* Plain RDP on 443, routed by the X.224 token: the token travels in clear before RDP's TLS and the gateway is not
  authenticated.
* TLS-wrapped RDP: `mstsc` cannot use it without a helper.
* rdpgw as a library or a fork: it dials whatever host the client asks for, its parser ignores `binary.Read` errors and
  allocates from wire lengths, it brings OIDC, Kerberos, NTLM, PAM and JWTs, and it disables HTTP/2 for its whole server.
  It is used unchanged, in the spike only.
* Microsoft's RD Gateway role: needs Windows and a C++ plug-in.
* A gateway on its own DNS name with `http/1.1` only (revision 1's fallback for Gate H): not needed, the gateway
  connection offers no ALPN.
* An RSA certificate used only for signing: not needed, ECDSA is accepted.
* In-protocol NTLM or HTTP NTLM as the authentication: not needed, Gate T is GO.

## Follow-ups

* One back end: the agent relay plus guacd can later serve browser RDP for installed devices, which removes RDP's dependence
  on MeshAgent. Until then MeshCentral's browser path stays, and the device dialog lists only its native sessions (main has
  no live list of MeshCentral sessions).
* A KDC proxy. A name-constrained internal CA. Trusting the publisher by policy.
* Optional, in G8: the agent changes A8's password once CredSSP is done, so a copied password is useless, only if the console
  survives it.

## Consequences

* ADR-0104 decision 5 is replaced: `rdpfile.go`, the `console.rdp` route, its golden files, `hostAddress.ts` and its note are
  removed by G4a, G4b and G6. The relay's package, table and agent package keep their names.
* The relay's routes for device RDP no longer need MeshCentral.
* The development scope still gates the whole feature.
* G2 and G4a start after A8 (`feat/hyperv-console-oneclick`) merges: both touch its code and its migration 97400.

## Proven on

Not yet. G8 fills this in: the owner's `mstsc`, off-net, through his instance's public name to a VM console, a guest RDP and
an installed device (P-G1); the scratch-stack proofs with vCenter VMs (P-G2 to P-G5); the Mac as information (P-G6).
Spike only so far: FreeRDP and `mstsc` through a stock gateway to a Hyper-V host's console and to an xrdp target.
