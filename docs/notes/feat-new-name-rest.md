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

## Continued (2026-12-03): what the second builder added

Migrations `92301` (`devices.agent_move_capable`) and `92302` (`devices.agent_mesh_host`).

* **ADR-0055 5b3's follow-up: an added name is routed and gets its certificate.**
  * The certificate service (`tlscert`) holds names added while it runs (`SetExtraNames`) and now also runs in `internal` TLS mode, where it holds only an added pair, answers HTTP-01 and TLS-ALPN-01 (edge, `moveCerts.route`), and is not shown on the Certificates page (`pageTLS`). A DNS install can add a pair too, to move to it (`tlsaddname` no longer refuses it; it refuses a name the server serves already, `ErrConfigured`; agents are asked about the authority's second certificate only on an IP install).
  * `addedOrigins` (app) is the pair as an origin, on the public URL's port: `newRouter` routes it (`router.added`), the session's origin check (`Sessions.WithExtraOrigins`) and the framing policy (`SecurityHeaders`' extra function) read it at each request.
  * **A bug found on the way, in rc.10 to rc.12:** CertMagic uses DNS-01 only when an issuer has a DNS solver, and the app always gave it one, so any name without DNS credentials could not be ordered or renewed. A second issuer for the same CA now holds the DNS solver and `routingIssuer` picks per name (`tlscert/routing.go`, test `TestNamesWithoutDNSCredentials...`). On the owner's host this matters at the next renewal.
  * **Agents reach a name through the system's roots as well as their CA file** (`agent/client` `transport`, ADR-0055 5b1 as the ADR describes it; the code only did so after a trust instruction, which an agent on an IP address never gets). Without it an agent enrolled on an address could not follow a move to a name.
* **Slice 4:** step 1's gate (`namemoves.StartBlockers`, `IncapableAgents`; **Start anyway**, **Update these agents** through `RequestAll`); the heartbeat records `agent_move_capable` (kept when a heartbeat reports no capabilities); the page's "Names in .env" card (lines to write after a move, **Move to the names in .env**, the servers' records, **Forget**), all in the console, no host command; `upgradeFrom` in release manifests (`scripts/release/upgrade-from` names 1.0.0-rc.5, which began recording each server's names; `manifest.sh` takes `UPGRADE_FROM`); `setup.sh --upgrade` warns when `.env` differs from the running server.
* **Slice 7:** `/auth/options` lists the names other keys are registered under; the sign-in page has **Use a passkey from <name>** for each (calls `/auth/passkey/begin?rpId=`); the session user carries `keysFromOldName` and the console shows a reminder to add a key at the new name when all of a person's keys are from an old name.
* **Slice 8:** step 5 counts MeshAgents on an old remote access name (the heartbeat records the host their settings name) and computers waiting for approval.
* **Slice 2:** `set-server` and its `capabilities` entry in the EasyPatch macOS agent (builds in the .NET SDK image; not run on a Mac).

## Proven, and where (second builder)

* **One whole move, locally, from the API:** a server started as `scripts/e2e/start-server.sh` starts one (fresh database and roles, `internal` TLS on `127.0.0.1:19443`, remote access on, no MeshCentral, no engine), Pebble as the certificate authority with its mock DNS, one EasyRMM agent in a container (host network, `/etc/hosts` for the names, enrolled on the IP address with the server's CA file). From the console API: **Add name** (both certificates ordered and stored, trusted after a browser confirmed through the name, signing in at the name works: routing, certificate, CSRF origin), **step 1** (the agent verified the name against Pebble's chain and the job key, switched, and its heartbeats arrived at `rmm.easyrmm.test`), **step 2**, **step 4**, **step 5**; after each the agent was in contact and recorded as on the name. The harness is in the builder's scratchpad (`proof/`), not in the repository.
  * What this did not exercise: step 2 had no MeshCentral to restart and no MeshAgent; step 3 had no single sign-on provider; no EasyPatch agent; no real browser; no real Let's Encrypt.
* Tests: `tlsaddname` (DNS install, hooks), `tlscert` (extra names, Pebble: no DNS credentials), `namemoves` (gate, servers, step 5 counts), `auth` (legacy passkey names), `app` (router with an added pair), `httpapi` (extra origins), `agent/client` (transport), web (step 1, `.env`, passkey button, reminder).

## Not done

* **Authentik** (slice 6): the names files, the blueprint's context values, the long-running `authentik-setup` with its liveness check, `names-status.json`. Not attempted: it needs the Authentik bundle test. Authentik's redirect URI for the new name still has to be added by hand there.
* **SAML**: the ADR does not mention it. A SAML provider's entity ID and ACS URL come from the primary name, so after step 1 the identity provider must be pointed at the new name by hand; **Test at** for SAML is not built.
* From slice 4: the shared-ID alert, the alert for a start with no record and for a confirmation that does not verify, the primary pair read by install commands for EasyPatch, `NOTIFY` on `name_moves`, and the host command `names move --to-env` (left out on purpose: no host step for operators).
* Step 5: the list of earlier install commands on the page; stopping renewal of the old name's certificate.
* The code-signing check of MeshCentral's new certificate (needs MeshCentral and a Windows MeshAgent), the restore drill and the contract-test additions (need the full bundle and the engine image).
* The self-check of an added name fetches `https://<name>/` on port 443; behind another port a browser confirmation is the evidence.
* A trust instruction for a host other than the agent's origin (the ADR's "would not trust the target by what it trusts" check for old agents) is not built; an agent without the new transport rule fails the check at step 1 and shows under **Computers that could not move**.
* Not run here: `make test-integration` as a whole, the Dex-backed SSO tests, `scripts/ci/check-coverage.sh` over the whole profile.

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
- **Fix: a certificate for a name without DNS credentials could not be ordered or
  renewed** (rc.10 and later): the DNS solver made DNS-01 the only challenge. A name
  whose zone has no credentials is ordered over HTTP-01 or TLS-ALPN-01 again.
- **A name added from the console is served and gets a Let's Encrypt certificate**,
  on an IP install (internal mode) and on a DNS install, to move to it. Agents with a
  CA file reach a DNS name through the system's roots too, so an agent enrolled on an
  address follows a move to a name. Step 1 waits for computers whose agent cannot
  follow (**Update these agents**, **Start anyway**); the page shows the `.env` lines
  to write and offers a move to a pair in `.env`; step 5 counts remote access agents
  and computers waiting for approval; the sign-in page offers the passkeys of an
  earlier name and a reminder asks for a key at the new one; release manifests can
  name a required upgrade stop. Migrations 92301 and 92302.
```
