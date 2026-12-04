# ADR-0061: what was left after slices 1 to 8

Branch `feat/rename-rest`, based on `release/1.0.0-rc.14`. Migrations `96001` and `96002` (the integrator renumbers them).

## Finding

The ROADMAP's "Next up" item 4 is stale: slices 2 and 5 to 8 were already built and merged (see the ADR's status line and the notes in `rename-slices.md`). This branch finishes what those notes listed as not done and that needs no owner, host or real browser.

## Built

* **Step 5 stops renewing the old name's certificate** (`tlscert.SetRetired`, `app/certretire.go`). The name stays held, so a browser that comes to it still gets the 421 `name_retired` answer; its certificate is not ordered again and no expiry alert is raised for it. A name with a security key registered under it as relying party ID keeps renewing (`auth.HasKeysAt`). Applied within 30 seconds on every server.
* **A confirmation that does not verify** (ADR "Failure reports") now audits `device.address_refuse` instead of `device.address_change_failed` and raises the platform notice `address_refused` for super administrators (`agentproto.ConfirmationRefused`, `agents.SetMoveNotices`). The page's "could not move" list still shows it.
* **Step 5's card** lists where to get new install commands (Add devices, and scripts, Group Policy, Intune and packages made from an earlier command).
* Docs: `docs/operations/moving-to-a-new-name.md`, ADR status line.

## Proven

* Unit: `tlscert` (`retired_test.go`), `agentproto` (`refused_test.go`), web `namesStep2.test.tsx`.
* Integration (PostgreSQL): `app` `TestCertRetirerFollowsStepFive` (a real move through step 5, key keeps the name), `agents` `TestARefusedConfirmationRaisesANotice`.
* .NET: `SwitchServerTests` (7) pass in `mcr.microsoft.com/dotnet/sdk:10.0` (slice 2's `set-server`).

## Second round: the three items left, decided in review (ADR amended)

* **SAML by console name and "Test at"** (migration 96001, `saml_confirmed_names`). Each name has its own entity ID and assertion consumer URL; the request names the name it started at and the flow remembers it; a completed sign-in confirms the name; `SAMLStartAt` sends a browser to a confirmed name; providers at first start are confirmed at their registered name (`SeedConfirmed`); step 4 waits for enabled SAML providers (`UnconfirmedAt`); `?test=1` starts at the name being tested. Metadata is served for the name it is read at. The Single sign-on tab has "SAML by name". Before this the SAML start redirected to the `.env` name, so after step 5 it would have hit a retired name.
* **`NOTIFY` on `name_moves`** (migration 96002, a statement trigger). `namemoves.Service.Listen` drops the cached moves at once on any change from any server and after each reconnection; the cache lasts a minute while listening, five seconds otherwise.
* **Trust instruction for a host other than the agent's origin.** `TrustPayload.TargetHost` and `TargetChains`, capability `tls.trust.host.v1`; the agent verifies them for the target name with the trust it would have there and widens on a pass; `origin` may be an IP address when a target host is present. The server sends it only to an agent that announced the capability. An IP-address agent could not be asked before.

Proven: unit (`agentproto`, `agent/trust`, web `samlNames.test.tsx`); integration on PostgreSQL (`sso` SAML names and sign-in confirmation, `namemoves` listening across two services, `tlstrust` target host to an IP-address agent). Not proven: a real identity provider at a second name, or a real agent moving to a name by this path (the move's gate still checks capability only, not these answers).

Step 1's gate (migration 96003, `device_tls_state.host_capable`): `namemoves.CannotTrust` lists computers that can follow a move but would not trust the new name, each with its reason; `StartBlockers` adds one line naming up to five; Start anyway overrides it. The page, after a refusal, offers **Start anyway**. Tested in `namemoves` (nine device shapes) and the web. The `./internal/database` integration package passed to completion (see the report).

## Not done

* `scripts/drill/backup-restore.sh --new-name` and `scripts/e2e/` were not extended: they exist already for the ADR's proofs and need the full compose stack, a certificate authority and an hour's wait.
* The host command `names move --to-env` (left out on purpose: no host step).
* Not run on a real machine: no Windows MeshAgent or real browser. `scripts/ci/check-coverage.sh` was not run over the whole profile.

## CHANGELOG

```
- **SAML has an entity ID and assertion consumer URL for each console name, confirmed by a sign-in and tested with **Test at**; every server hears a move change at once; an agent on an IP address can be asked to verify and trust the new name** (migrations 96001 and 96002).
- **After step 5 of a move, the old name's certificate is no longer renewed** (unless a
  security key is registered under it), and a computer that cannot trust the new address
  raises a notice for super administrators (`device.address_refuse`). Step 5's card says
  where to get new install commands.
```
