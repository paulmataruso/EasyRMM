# fix/log-store-default: collected logs on in every install

## What changed (for the changelog)
* Fixed: collected logs were off on every real install (rc.15 answered
  `503 logs_unavailable` on every `/logs` and `/collected-logs` call). The log
  store (`logs-postgres`) is now a normal Compose service and `setup.sh` (new
  install and `--upgrade`) makes its three passwords in `.env`. No host step.
* `setup.sh --upgrade` adds the passwords to an rc.15 `.env`, keeps values
  already set, and is idempotent. The console's Upgrade runs it, so it carries
  the keys.
* The updater starts `logs-postgres` but does not wait for it, so a store that
  does not come up never rolls an upgrade back.
* Docs: log-collection.md (the log store), logs-page.md, upgrading.md
  ("Upgrading from rc.15"), backup-restore.md ("The log store"), docker.md,
  `.env.example`, and the ADR-0060 amendment (decided in review).

## Decisions (decided in review)
* **Normal service, not `COMPOSE_PROFILES=logs`**: no profile to keep in `.env`,
  nothing for the updater or the operator to get wrong, and the bundle check
  can assert it. The image is the main database's, so the manifest's image list
  is unchanged.
* **Connection strings are built by Compose from the passwords, not written to
  `.env`** (a deviation from the brief): the updater's `.env` rules accept only
  letters, digits and `._/:@,+-`, and the strings hold `?` and `=`, so an
  `.env` with them would be refused by every updater run. Setting the two URLs
  in `.env` still overrides, for an external server.
* **Backups**: following ADR-0060 the store stays outside the data root and out
  of the updater's backup; a rollback keeps it. The guide documents what that
  gives the operator and an optional `pg_dump` (command run against a real
  container).
* ADR-0060 describes `logs-db-init`, a store ID and `--adopt-logs-store`; none
  exist in the code. Not built here. Consequence: passwords reach the store at
  its first start only.

## Proven where
* Real container: a probe started only `logs-postgres` from this Compose file
  with generated passwords; the app and owner roles both signed in over
  loopback 15433, and the documented `pg_dump` ran.
* `deploy/scripts/setup-logs_test.sh` (new, root, wired into backend-tests.yml):
  fresh install, rc.15 `.env` upgrade, second upgrade identical, values kept,
  Compose strings via `docker compose config`. Also ran setup-mail and
  upgrade-stop tests; shellcheck on the changed shell.
* `updater/internal/host` unit test (`TestStartDoesNotWaitForTheLogStore`) and
  the package's existing tests.
* Not run here: `scripts/e2e/bundle.sh` and the Playwright bundle spec (they
  build images and need the shared runner). Additions: bundle.sh checks the log
  store runs and accepts connections; the spec polls `/api/v1/logs/searches`
  and `/api/v1/logs/usage` for 200 (there is no bare `/api/v1/logs`);
  check-bundle.sh asserts the service and the `fill_secret` lines. Web
  typecheck and lint not run (no node_modules).

## Not done
* No console Upgrade on a real host; no real rc.15 to next-release upgrade.
* A store initialised by hand with other passwords keeps them only if they are
  in `.env`.
