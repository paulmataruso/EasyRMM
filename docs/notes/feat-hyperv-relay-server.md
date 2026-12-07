# feat/hyperv-relay-server: WP-A2, the server relay (Hyper-V access, step 4b)

Branch `feat/hyperv-relay-server`, from `origin/main` (rc.25) with `feat/hyperv-access-adr`, `feat/hyperv-access-spike` and
`feat/hyperv-guacd` merged. Plan: `HYPERV_ACCESS_PLAN.md` rev 2, sections 6.1, 8, 10 and 12. Nothing here touched a real host;
the tests use a fake guacd (a TCP server speaking the handshake and then dialing the relay's listener), a fake host agent and a
fake viewer over real WebSockets, against a real PostgreSQL.

## What is in it

| Where | What |
|---|---|
| `internal/guacproto/` | instruction parser (strict, canonical), the browser allow-list (`Policy`), the guacd handshake (credentials built from bytes, never a string, zeroed after the write), batch reader, `FuzzParse`, `FuzzPolicy`; 99 percent |
| `server/internal/hyperv/relay/` | `Open`, tickets, agent stream, viewer stream, guacd bridge, close paths, reaper, settings, `.rdp` builder, `SQLGuests` |
| `server/internal/httpapi/hypervapi/relay_routes.go` | sessions (POST, GET, DELETE), the viewer stream, `console.rdp`, the credential flag, the platform and organization settings |
| `server/internal/httpapi/agentapi/hypervrelay.go` | the agent's stream route (signed request, token in the header only) |
| `server/internal/rdpcreds/hyperv.go` | `OpenForHyperv`, `SetAllowedForVMConsole`; `OpenForSession` is the same function with no Hyper-V context |
| `server/migrations/97100_hyperv_relay_sessions.sql` | the session table (RLS), `hyperv_org_settings`, `device_rdp_credentials.allowed_for_vm_console`, two new `remote_grants` kinds |

## Shared lines this package touched (hunks for the integrator)

* `server/internal/app/app.go`: `Deps.HyperVRelay`, one call in `buildRemote`, `NewRelay(...).Register`, `.WithHypervRelay`, `Run` and `Shutdown` in `Run`. The rest is in the new `app/hypervrelay.go` (the jobs adapter, and the hook that ends a session when `relay_open` finishes with a refusal code).
* `server/internal/httpapi/agentapi/agentapi.go`: a field and one `registerHypervRelay` line.
* `server/internal/config/config.go`, `deploy/docker-compose.yml` (server service): `EASYRMM_GUACD_ADDRESS` and `EASYRMM_GUACD_GATEWAY` (WP-A1's names). The server binds its one-shot listener on the gateway address (the host owns it; the server runs on the host network) and only from guacd's own address.
* `internal/hvaccess/contract.json`, regenerated (see below).

## Departures from the plan, and what the spike changed

1. **Paused is accepted** (contract change): the spike showed a paused VM shows its frozen screen. `contract.json`, the generated files, the contract note and `access.test.ts` follow.
2. **A second console takes over the first** (the spike), so the plan's "refused with the other operator's name" is not used. The same web session replaces its own first console (`replaced`); another person's open is allowed, and the answer carries `takesOver` (their labels) for the dialog to say "opening this will disconnect the other console".
3. **Viewer agreements, now in `contract.json` (`api`)**: open path, stream path, agent stream path, ticket query parameter `ticket`, `noReconnectReasons` (`session_revoked`, `user_disabled`; close codes 4005 and 4006). The open body is `{kind, address?, port?, confirm?, credential, size:{width,height}, dpi}`; the answer is `{sessionId, streamPath, ticket, expiresAt, endsAt, idleMinutes, takesOver}`.
4. **Tunnel-internal opcode.** The Guacamole WebSocket tunnel's library sends its own ping with the empty opcode. The server answers it and never forwards it; it is not on the allow-list and does not count as activity. The first message to the viewer is the tunnel identifier (`0.,36.<session id>;`).
5. **A refusal code** (not one of the close reasons) ends a session with WebSocket code 1008 and the code as its text; the viewer shows the contract's sentence. A refusal before the viewer connects answers the stream request with 409 and that code (only to the person who opened it).
6. **R-A5 (guacd's port has no authentication).** The one-shot listener is bound only after the ticket is redeemed and the agent is ready, accepts exactly one connection from guacd's address (others are dropped and do not use up the accept), and is closed at once.
7. **`vm_busy`** reads open `hyperv_operations` only. WP-A6 must add its open install (`hyperv_agent_installs`) to the same check in `vmBusy` (`relay/store.go`).
8. **Linked guests** come from `hyperv_guests` (WP-G: `host_device_id, vm_id, guest_device_id, link_state`), which is not on this base. `SQLGuests` reads it and counts only `link_state = 'linked'`; the tests use a fake. `relay.New` refuses to build without a `Guests`, so the second check cannot be skipped by omission. WP-G must merge before this is wired live.
9. **Typed-credential hold**: zeroed when the handshake ends, or after 20 seconds, whichever is first; the timer stops while the handshake reads them.
10. The `purpose` column equals the kind (console, guest_rdp); there is no separate setting.
11. IPv6 zones and link-local scopes are refused at the server for a guest address; the agent applies the full rules of plan section 5.2 (APIPA on a host vNIC) and may be stricter, never looser.
12. Not done here: a real-guacd end-to-end (the fake speaks the same handshake; WP-A1's `guacd-check.sh` covers the real image), the proof on HV1 (P-A).

## Tests (every case of the plan's row)

`go test -tags integration ./server/internal/hyperv/relay/` (needs `make test-db`):

* tickets: single use (hash cleared in the same statement), 30 seconds (29 works, 31 does not), web session and user bound, Origin missing or foreign refused, never in the log (the access log drops the query, the service never logs it);
* the agent's token: header only, device bound, 20 seconds, single use;
* allow-list: every opcode outside the contract, bad arguments, partial and binary messages, clipboard on a console and when the organization forbids it, tunnel pings answered and not forwarded;
* `vm_busy`, the limits (operator 3, host 6, organization 25, server 200), second-open rules, guest address and port rules, state refusals (Off, Saved refused; Paused accepted);
* credential zeroing (after the handshake, after a refusal, after a failed job, after the hold);
* RLS (another organization sees no row), the list and end for another site and organization, a host-site administrator without rights on the linked guest gets 404 for both kinds and for `console.rdp`;
* no secret in any row, audit record, grant or log, and no column that could hold one; the contract's column list equals the table's;
* close paths: browser, agent close with every reason, agent lost (ping), idle, hard timeout, web session revoked or expired, user disabled, VM stopped, VM moved, operator and manager end, server stopping, server restarted, setup timeout;
* settings (platform and organization), purge of rows closed over 90 days, guacd errors mapped to refusal codes.

Also `server/internal/rdpcreds` (`OpenForHyperv`, the flag, audit `purpose` and `vmId`), `httpapi/hypervapi` (every route, 89.9 percent against a floor of 80), `httpapi/agentapi` (the route), `config` (the two addresses).
