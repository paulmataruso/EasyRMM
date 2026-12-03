# ADR-0061 slices 2 and 5 to 8: what was built, what was not

Branch `feat/new-name-rest`, based on `origin/main` (rc.12). Migrations `91101` to `91104` (the integrator renumbers them). One commit per slice.

## Built

**Slice 2, the EasyPatch agent's `set-server`.**
* C# (`easypatch/agent`): `AgentRuntime.SwitchServerAsync` checks in at the new address with the agent's own credential and writes `ServerUrl` only if that succeeds. A refused credential does not mark the agent revoked, jobs in the probe's answer are not taken, and any failure leaves everything as it was. `set-server <url>` on Linux (`easypatch-agent`) and Windows (`EasyPatch.Agent.exe`): stops the service, takes the instance lock, switches, rewrites the bootstrap settings keeping proxy and authority, starts the service. `status --json` lists `capabilities: ["set-server"]`.
* EasyRMM agent: announces `move.easypatch`; `MovePayload.Agent` may be `easypatch` (`VerifyMoveFor`, `ErrMoveAgent`); `agent/move.EasyPatchMover` makes the same address check as for its own move, then runs `set-server`, then reports on `/move` with `agent: easypatch`; `Follower.FollowEasyPatch` moves the EasyPatch agent after the agent's own change of address (move, fall-back, `set-server`), at each start. Inventory carries the EasyPatch agent's `capabilities`.
* Server: offers the `easypatch` move to a device whose inventory shows an enrolled EasyPatch agent, listing `set-server`, on an address of a move, whatever address the EasyRMM agent uses; EasyRMM's own move comes first. Audit records carry `agent`.

**Slice 5, MeshCentral's move (step 2).** `POST /api/v1/settings/names/remote` (step-up, confirmation). Migration 91101. The name MeshCentral serves under is `.env`'s until step 2, then the move's, and `.env`'s again after Move back (`namemoves.MeshActive`). `app/meshfollow.go` applies a change within seconds on every server on the database: MeshCentral's `config.json` (its start script restarts it), the heartbeat's `meshAgent.server`, remote session links and the certificate listener's name. Ten minutes between step 2 and its reversal either way. The page lists computers that could not move, with the agent's reason.

**Slice 6, sign-in and browsers (steps 3 and 4).** Migration 91102. One redirect URI per console name: a provider has a set of confirmed names (`sso_confirmed_names`), a sign-in starts at a name only when it is confirmed there (a completed sign-in confirms it; `?test=1` is the **Test at** link), otherwise the browser is sent to one that is. Providers that exist at first start are confirmed at the name they were registered for. The Single sign-on tab shows each name's exact URI. Step 4 (`POST .../redirect`): the old console name sends browsers to the new one with 308 (never IP addresses, `/.well-known/`, agent paths, MeshCentral); it waits for unconfirmed providers and for people whose only second factor is an old key, and **Redirect anyway** overrides.

**Slice 7, passkeys on the new name.** Migration 91103: `rp_id` and `last_used_origin` on `user_webauthn_credentials`. One WebAuthn instance follows the primary name (`SetWebAuthnNames`); each ceremony names the ID of the keys it asks for (new ID's first, the old ID's if those are all the person has). `GET /.well-known/webauthn` lists the console's current origins while keys exist under that host. From step 4 only the primary is an accepted origin. An IP install that moves to a name gets keys at the name. The account page marks keys from an old name.

**Slice 8, removing the old name (step 5).** Migration 91104. `POST .../remove`: needs step 4; waits for the updater's rollback window (read from its `status.json` at the moment, plus an hour) and for every device seen in 30 days to have EasyRMM agent and EasyPatch agent off the old names; **Remove anyway** overrides. Afterwards the old names (never IP addresses) answer 421 `name_retired` with the command to move a computer by hand, Move back and the earlier steps are refused. Restore guide: the `server-id` row and the cost of restoring across a move.

## Proven, and where

* Go unit and PostgreSQL integration tests for every slice: `agentproto`, `agent/move`, `agent/easypatch`, `agent/inventory`, `namemoves` (85%, floor 80), `agentapi` (the real handler, ring and database: the instruction verified with the agent's own `VerifyMoveFor`), `sso` (names), `auth` (a software authenticator: an old key at the new name through the related origins rule, a new key under the new ID, narrowing at step 4, the well-known document, step 4's list).
* .NET: in `mcr.microsoft.com/dotnet/sdk:10.0`, `SwitchServerTests` (7 tests: success, probe takes no job, unreachable, refused credential keeps the agent active, same address, plain http, not enrolled). The Linux and the Windows agents both build.
* Web: vitest for the page (steps 2, 4, 5) and the Single sign-on card; typecheck.
* Not run here: the Dex-backed SSO integration tests and `make test-integration` as a whole (they need Dex and MeshCentral containers); the coverage script over the whole profile. The packages with floors that I touched were measured on their own: `agent/move` 91, `agent/easypatch` 93, `agent/inventory` 96, `namemoves` 85.

## Not done

* **No run on a real computer or a real browser.** Nothing was proven end to end with a real server, a real agent in a container and a real DNS name; the owner's host was not touched. The Windows `set-server` was built, not run.
* **ADR-0055 5b3's follow-up is not here**: an added DNS name is not yet routed as an origin by `newRouter` (`docs/notes/5b3.md`, item 2). A move needs the new name to be a configured origin (`EASYRMM_PUBLIC_URL`, IP access, or the names the edge answers on); until that wiring exists, a move on a DNS-to-DNS install has no route for the new name.
* **Authentik** (slice 6): the names files, the blueprint's `!Context` values, the long-running `authentik-setup` with its liveness check, `names-status.json`. Authentik's redirect URI for the new name still has to be added by hand there. A provider of the deployment shows as any other one.
* The legacy-passkey button on the sign-in page (the API takes `?rpId=` on `/auth/passkey/begin`), the banner after sign-in asking for a key at the new name, and **Test at** for SAML providers (SAML still uses the configured public URL).
* From slice 4's list, still open: the step 1 gate (**Start anyway**, **Update these agents**), the `.env` machinery (offered per server, `names move --to-env`, **Forget**), the shared-ID alert, `setup.sh --upgrade`'s warning, `upgradeFrom`, the primary pair read by install commands for EasyPatch, the alert for a confirmation that does not verify, `NOTIFY` on `name_moves`.
* Step 5: MeshAgents and computers waiting for approval on an old name are not counted; the list of earlier install commands is not on the page; the certificate of the old name is not stopped being renewed.
* The restore drill, the contract test (`scripts/contract/easypatch.sh`) additions, and a check of whether MeshCentral's new code-signing certificate makes Windows MeshAgents download a re-signed build (slice 5).
* The EasyPatch macOS agent has no `set-server`; it does not list the capability and is left on its name.

## CHANGELOG

```
- **Move EasyRMM to a new name, from the console, all the way**
  ([ADR-0061](docs/architecture/adr/0061-moving-to-a-new-name.md), slices 2, 5 to 8).
  The EasyPatch agent has `set-server` and moves with the EasyRMM agent, checking in at
  the new address first. Settings > Names takes remote access to its new name (step 2),
  sends browsers from the old console name to the new one (step 4) and retires the old
  name (step 5, waiting for the updater's rollback window and for every computer seen
  lately). Single sign-on has one redirect URI per name and starts a sign-in only at a
  name the provider has accepted. Security keys keep working at the new name, and new
  ones are made there. Migrations 91101 to 91104.
```
