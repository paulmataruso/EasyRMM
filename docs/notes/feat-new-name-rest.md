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

* **One whole move, locally, from the API:** a server started as `scripts/e2e/start-server.sh` starts one (fresh database and roles, `internal` TLS on `127.0.0.1:19443`, remote access on, no MeshCentral, no engine), Pebble as the certificate authority with its mock DNS, one EasyRMM agent in a container (host network, `/etc/hosts` for the names, enrolled on the IP address with the server's CA file). From the console API: **Add name** (both certificates ordered and stored, trusted after a browser confirmed through the name, signing in at the name works: routing, certificate, CSRF origin), **step 1** (the agent verified the name against Pebble's chain and the job key, switched, and its heartbeats arrived at `rmm.easyrmm.test`), **step 2**, **step 4**, **step 5**; after each the agent was in contact and recorded as on the name. The harness is committed as `scripts/proof/new-name/` (see the third builder's section).
  * What this did not exercise: step 2 had no MeshCentral to restart and no MeshAgent; step 3 had no single sign-on provider; no EasyPatch agent; no real browser; no real Let's Encrypt.
* Tests: `tlsaddname` (DNS install, hooks), `tlscert` (extra names, Pebble: no DNS credentials), `namemoves` (gate, servers, step 5 counts), `auth` (legacy passkey names), `app` (router with an added pair), `httpapi` (extra origins), `agent/client` (transport), web (step 1, `.env`, passkey button, reminder).

## Continued again (2026-12-03): the third builder

Migration `93701` (`server_instances.server_id`).

* **Slice 4's alerts (platform notices, `notify.RaisePlatformNotice`):** `serverenv.Recorder` now checks each minute whether another live process names its server ID (a copied data directory; `server_id_shared`: a row seen in the last 2 minutes, both rows refreshed after the later start, so a restart's last row never counts), marks its own `server_instances` row with the ID, raises `server_no_record` once after its first write when no server has a record and the database has users (an upgraded install; the notice lists the computers seen in 30 days whose recorded origin `.env` does not serve, with the recovery), and raises `server_record_failed` while the write fails, resolved when it works.
* **The self-check of an added name** (`tlsaddname`) asks the public URL's port (`Deps.Port`, `publicPort(cfg)`), the port the added names are served on, not 443.
* **MeshCentral's code-signing check (step 2).** Result: on a rename with its data kept, MeshCentral 1.3.1 keeps the agent certificate (the hash MeshAgents pin as `ServerID`) and the root, and makes a new web certificate and a new code-signing certificate named for the new name, then signs the Windows agents again. The page and `docs/operations/moving-to-a-new-name.md` now say so before step 2. Proof harness: `server/internal/meshcentral/rename_codesign_test.go`, build tag `meshcodesign` (not in CI; needs docker and the MeshCentral image).
* **Contract test** (`server/internal/easypatch/contract_test.go`, "an agent that follows a change of address"): against the real engine (1.13.8 built from `easypatch/`), the same agent credential checks in at a second name of the engine, a check-in that takes nothing leaves the job to be delivered again at the next one, and an unknown credential is refused.
* **The move's proof harness** is `scripts/proof/new-name/` (shell and Python, not in CI; `README` in `run.sh`'s header): Pebble, a server in internal TLS mode, one agent in a container; add a name, steps 1, 2, 4, 5 from the console API. It needs `rmm.easyrmm.test` and `mesh.rmm.easyrmm.test` in `/etc/hosts`.

## Proven, and where (third builder)

* Integration tests on PostgreSQL for the recorder's notices (`serverenv`, with `-race`); `tlsaddname` unit tests for the port, against a TLS test server on a non-default port.
* MeshCentral: the harness above, run here against `ghcr.io/ylianst/meshcentral:1.3.1` (signer `mesh.old.test-...` became `mesh.new.test-...`, agent certificate identical, Windows agents signed again).
* The contract suite ran in full against the engine built here (pass).
* The proof harness was run again on this machine through adding a name (both certificates from Pebble, the name verified, reachable).
* Not proven: that a Windows MeshAgent accepts an update signed by the new certificate (no Windows MeshAgent). EasyRMM's agent installs MeshAgent from its own signed download, so the Authenticode signer matters only for MeshAgent's own updates and reputation tools; this is reasoning, not a test.

## Not done

* **Authentik, what is left of slice 6:** `names-status.json` (the setup service reports failures in its log and through its health check only), and the console showing Authentik's state next to the provider. A SAML or other OIDC provider's redirect URI is still the operator's to register (the page shows the exact URI).
* **SAML**: the ADR does not mention it. A SAML provider's entity ID and ACS URL come from the primary name, so after step 1 the identity provider must be pointed at the new name by hand; **Test at** for SAML is not built.
* From slice 4: the alert for a confirmation that does not verify, the primary pair read by install commands for EasyPatch, `NOTIFY` on `name_moves`, and the host command `names move --to-env` (left out on purpose: no host step for operators).
* Step 5: the list of earlier install commands on the page; stopping renewal of the old name's certificate.
* A trust instruction for a host other than the agent's origin (the ADR's "would not trust the target by what it trusts" check for old agents) is not built; an agent without the new transport rule fails the check at step 1 and shows under **Computers that could not move**.
* Not run here: `make test-integration` as a whole, the Dex-backed SSO tests, `scripts/ci/check-coverage.sh` over the whole profile.

## Continued again (2026-12-03): the fourth builder, Authentik

No migration.

* **Authentik follows the console's names (slice 6, ADR-0061 "Authentik").**
  * The server (`app/authentiknames.go`, `EASYRMM_AUTHENTIK_NAMES_DIR`, set by the compose file when Authentik is chosen) writes `primary` and, from step 1 until step 5 (`namemoves.OpenFrom`), `old` into `<data root>/authentik-names/`, whole-file replaced, at start and within 5 seconds of a change. It also confirms each name for the deployment's provider (`sso.ConfirmDeployment`), since authentik-setup registers its redirect URI.
  * `authentik-setup` (`docker/authentik/setup.py`) stays running (`restart: unless-stopped`, mounted read-only on the names directory). It reads each file with `O_NOFOLLOW`, a regular file of at most 512 bytes holding `https://host[:port]` only; a file that fails is not used and is logged. At start, when a file changes (polled every 2 seconds) and every 5 minutes it writes the names into the blueprint instance's context, compares what Authentik holds (redirect URIs as a set, enrollment redirect, launch URL, client secret) and applies the blueprint again only if they differ. Its health check is a liveness mark written after each round that finds Authentik in step. `.env`'s `EASYRMM_PUBLIC_URL` is no longer an input of the blueprint.
  * The blueprint reads `public_url` and `old_url` with `!Context`: one redirect URI per name, the enrollment flow's redirect and the launch link are in entries of their own with `conditions: [!Context public_url]`. Differences from the ADR text, found by running it: Authentik refuses to create a provider without redirect URIs and a static redirect stage without a target, so each is made once with a placeholder (`state: created`; the URI is `https://easyrmm.invalid/...`) and every later apply leaves an existing object's values alone; and authentik-setup applies the blueprint itself (the importer, as before) rather than sending the worker's task, so the result is checked at once.
  * `setup.sh` makes `authentik-names/` (owner 65532) in every mode; the drill's wait for Authentik now waits for `healthy`.
* **The restore drill (item 9)**: `scripts/drill/backup-restore.sh --new-name` (docs/development/drills.md). Backup before a name exists; add the name through Pebble, take step 1 (the agent follows); lose the host; restore by hand onto the same version; the agent falls back to its previous address after its real hour and runs a job. It also sets `EASYRMM_IP_ADDRESSES` for the drill address and writes a Compose override for Pebble (not in the backup).

## Proven, and where (fourth builder)

* `scripts/e2e/authentik.sh`, whole, on this machine with the real Authentik 2026.8.5 images, a browser (Playwright Chromium), the patching engine: 10 of 10 (the old nine, rewritten for the long-running service, and a new test 10: the `old` file makes Authentik accept both redirect URIs and removing it leaves one; a link, an over-long file, a path and a non-https primary are refused and Authentik keeps what it holds). Test 8 (`.env` changed, `docker compose up -d`, sign in at the new URL through Authentik) found that a sign-in started at the old name, because the provider was not confirmed at the new one; fixed by `ConfirmDeployment`.
* The blueprint applied to a bare Authentik database with no context, the primary only, primary and old, primary only again, none: the objects were as expected each time.
* The restore drill, `--new-name`, passed whole on this machine (2026-12-03, 77 minutes): the real stack from the checkout, Pebble, an agent in a container. Not proven: the same with a MeshAgent (the container has none), with a Windows or a macOS computer, or with an EasyPatch agent.
* The names directory is `<data root>/authentik-names/`, not `authentik/names/` as the ADR says: Compose creates a bind mount's missing directory, which would have put an `authentik/` directory in every install and made the guide's and the drill's "is Authentik in this deployment" check wrong.
* Not run: a real move (step 1 to step 5) with Authentik: the test writes the `old` file as the server does. Unit tests for `writeName` and `OpenFrom`; no integration test for `ConfirmDeployment` (the SSO integration tests need Dex).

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
