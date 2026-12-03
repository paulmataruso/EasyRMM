# ADR-0061: what was left after slices 1 to 8

Branch `feat/rename-rest`, based on `release/1.0.0-rc.14`. No migration.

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

## Not done

* `scripts/drill/backup-restore.sh --new-name` and `scripts/e2e/` were not extended: they exist already for the ADR's proofs and need the full compose stack, a certificate authority and an hour's wait.
* SAML names and "Test at" for SAML; `NOTIFY` on `name_moves` (a 5 second cache stands in); a trust instruction for a host other than the agent's origin; the host command `names move --to-env` (left out on purpose: no host step).
* Not run on a real machine: no Windows MeshAgent or real browser. `scripts/ci/check-coverage.sh` was not run over the whole profile.

## CHANGELOG

```
- **After step 5 of a move, the old name's certificate is no longer renewed** (unless a
  security key is registered under it), and a computer that cannot trust the new address
  raises a notice for super administrators (`device.address_refuse`). Step 5's card says
  where to get new install commands.
```
