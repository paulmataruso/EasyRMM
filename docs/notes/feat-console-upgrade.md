# feat/console-upgrade

Changelog: Settings > Updates (was Deployment) lists the channel's newest verified releases with their release notes, with
**Upgrade to vX**, **Check now** and, for 24 hours after an upgrade, **Roll back**, and follows the attempt (step N of 7, result,
a waiting or refused request with its reason). An upgrade and a rollback need a step-up and write an audit record. The host
updater carries them out (ADR-0052 feature 4b; amended, "Requests from the console, as built").

## Built
* Updater: `requests_console.go` (upgrade, rollback, check requests; waits for the lock with the file left in place;
  hourly limit; `request.json`), `releases.go` (`releases.json`, six newest, verified, notes), `fetch.GitHub.Notes`; the hourly
  run refreshes the list. No migration.
* Server: `updaterapi` takes the step-up, refuses at once what the page would not offer (409 codes `updater_*`), serves
  `request` and `releases` in `GET /updater/status`. Console: `DeploymentTab` rewritten, tab renamed Updates.
* e2e: `scripts/e2e/start-server.sh` gives the server status and requests directories in the run directory.

## Proven where
* Go unit tests (updater host, fetch, updaterapi), vitest (deployment.test.tsx), Playwright `updates.spec.ts` (the spec plays
  the updater by writing its files). The drill result is in docs/development/drills.md.

## Not done
* The rollback guards of ADR-0052 (a console rollback past a key or name change strands agents; the dialog says what is lost).
* A real upgrade from the console on a real host with the path unit under systemd.
