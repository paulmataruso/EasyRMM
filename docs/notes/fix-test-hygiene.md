# fix/test-hygiene

Test debts paid. No product behaviour changes, except two small ones named below.

## What changed (for the changelog)

- Coverage floors lowered to ship rc.5 (and some earlier ones) are raised again, each with tests of real behaviour:
  - `reportsapi` 49 to 90: the report and scheduled-report routes against a real database.
  - `sso` 55 to 85 and `ssoapi` 57 to 90: SAML sign-in and provider management against a SAML identity provider that
    signs its responses (the library's own), the OIDC routes and step-up against Dex.
  - `inventoryapi` 80 to 90, `alertsapi` 79 to 90, `tlsapi` 80 to 85, `tlsdns` 12 to 90, `tlsdnsapi` 16 to 90.
  - `inventory` 84 to 85, `keystoreapi` 72 to 85 (already met by the existing tests), `easypatch` 89 to 90 (bulk hold,
    release, removal and tags had no test), `agent/client` 88 to 90, `internal/eventrules` 80 to 90,
    `server/cmd/easyrmm-server` 65 to 80 (the `incident` and `job-key` commands), `app` 79 to 81 (the same commands
    reach `app.JobKey` and `app.IncidentRestored`).
  - `jobkeys` 86 to 88: raised as far as the tests written here honestly take them.
- `tlsdns.Deps` has a `NewProvider` hook (like its `Resolve`), so the service is tested without a DNS server or the
  network. `Save` no longer computes a sealed value it never used.
- The month-end allowances (`monthEndBug`, `monthEndsToday`) are gone from the contract and bundle tests: the engine
  has kept a month-to-date report month to date since 1.13.0, and every engine the tests run against is later.

## Flaky tests

- `TestRenewalFollowsTheARIWindow`: its last assertion read the storage's lock map without its mutex, and treated a lock
  held at that instant as a leak. CertMagic's maintenance takes that lock while it checks the new certificate, so under
  load the test failed (2 of 8 parallel runs before). It now waits, under the mutex, until every lock has been given
  back; a lock that is really leaked still fails it after 30 seconds (12 of 12 parallel runs pass after, with `-race`).
- `agent/winevent` `TestRunFilesReadsTheInputAndWritesTheResult`: already fixed on main (it reads `cancels` under the
  fake's mutex). `-count=50 -race` passes.
- `web/e2e/console.spec.ts`, the Directory tab test: it used `isVisible({ timeout })`, which does not wait, to decide
  whether the step-up dialog had opened, and the dialog opens from the server's answer. It now reads that answer, and
  handles the dialog when the answer says so. The test's time limit is raised to cover the wait for the authenticator's
  next time step.

## Proven where

- Go tests: against a real PostgreSQL, Dex, Mailpit and the engine's stand-in, on this machine. Not run here: MeshCentral
  (`internal/meshcentral`, `internal/remote`, parts of `app` and `jobs` need it), and the Windows-only parts.
- Floors measured here are lower bounds of what CI measures: the full run was cut short (the `app` package timed out
  under load, MeshCentral was not running), so floors that depend on it were raised only to a value this run proves.

## Not done: floors not back at their earlier value

- `app` is at 81 (was 85 before rc.5), `agentapi` stays at 85 (was 88), `tlscert` stays at 85 (was 90), `agents` stays at
  87 (was 88), `jobkeys` is at 88 (was 90). New tests were added for each (private package download and live output
  for `agentapi`, the DNS challenge dispatcher and the move wait for `tlscert`, Defender events for `agents`, host
  reads, offers it leaves out and failing tables for `jobkeys`), but what is left is mostly database error returns, and
  the parts of `app`, `agentapi` and `tlscert` that need MeshCentral or a full run to measure.
