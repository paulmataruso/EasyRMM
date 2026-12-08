# feat/rdgw-relay (G2: relay lifecycle for the Remote Desktop app)

Base: `feat/rdgw-adr` (G0), merged with `feat/hyperv-console-oneclick` (A8, migration 97400) and `fix/hyperv-relay-keepalive`
(rc.33). Conflicts were in the generated contract copy (regenerated with `gen.sh`), `open.go` (both checks kept) and the
console script pin (regenerated).

## What changed (for the changelog)

* `hyperv/relay` has the front interface of ADR-0107, exactly as written there: `Front` (`Ready`, `Conn`, `Kind`) and `Conn`.
  The guacd path is the browser front (`guacdFront`). The native front is a synchronous pipe (`pipeFront`); the gateway's
  tunnel is the other end. `live.raw`, `live.rawReady` and `atomicConn` are gone.
* One verdict per kind and per front (`reaper.go`): idle input only for a browser session; web session revocation and its
  absolute expiry, never its 2-hour idle expiry; a device RDP session checks its device (in the organization, relay capability)
  instead of a VM, so it no longer ends as `vm_moved`; `feature_off` for a native session when `rdgw.enabled` or the
  organization's `native_enabled` is off (the watch for native sessions runs every 30 s).
* Rights are read again every 5 minutes for both fronts (`rights_removed`). There is no hook that announces a role or
  membership change today, so the 5-minute check is the only one. It needs `Config.Caller` (the wiring adapts
  `auth.Service.LoadPrincipal`); `New` refuses a service without it.
* `EndForDevices` also ends the sessions whose VM links a moved guest computer, on both fronts.
* The reaper: a pending native row lives until its token expires plus 30 s (`not_connected`); a redeemed row with no channel
  ends 45 s after the redemption (`setup_timeout`). The agent's stream token is valid 45 s from `agent_issued_at` (set at
  channel create), falling back to `created_at` for a browser row. Every time in these queries comes from the service's clock,
  not from SQL `now()`, so tests move time.
* Native session API for G4a and G3 (`front_native.go`): `OpenNative` (the download's row; no guacd check; no job),
  `RedeemNative` (the one redemption statement and the checks after it; `*NativeDenied` with a `GatewayDenials` code, audited as
  `rdgw.tunnel_denied`), `NativeSession.Attach` (re-reads rights, issues the agent token, pushes the job for the kind, waits up to
  20 s for the agent, returns the client end of the pipe), `NativeSession.Close(reason)`. `OnNativeClosed` is called when a
  native row closes, for removing a console's temporary account (A8).
* Jobs per kind: the relay asks for `relay_open`/`relay_close` (Hyper-V module) or `remote.rdp_relay_open`/`_close` (device RDP).
  `relayJobs` in `app/hypervrelay.go` names the action; the result hook accepts the Hyper-V module and `modules.Remote`.
* Audit: device RDP rows use the `remote.rdp_native_*` names, target type `device`; VM rows carry `front`.

## Proven

Integration tests against PostgreSQL with a fake clock, one per row of the lifecycle table: `front_native_integration_test.go`
(redemption at 119 s and 121 s, the agent stream 44 s and 46 s after channel create, a native pending row past the browser
reaper, no guacd needed, job at channel create and not at download, device kind, idle, web session, rights, feature off, client
lost and slow viewer, host and linked-guest moves, each end path). Unit tests in `app` for the hook and the action names.
Nothing here was proven on a real computer.

## Not done

* The gateway protocol (G3), the token, `rdgw` API and settings screens (G4a), the web (G6).
* A8's account is made by the agent inside `relay_open` today. A native console needs the account at download time; that and the
  agent's removal of it on `OnNativeClosed` belong to G4a and G5. `stopRelay` is sent only for a session whose job was pushed.
* `NativeSession` has no `Auth` method: the redirection flags and idle timeout come from G4a's settings.
* `capability_missing` is also used at channel create when a device agent lost the capability (`agent_lost` in the row); a VM
  that moved between download and connect answers `device_moved`.
