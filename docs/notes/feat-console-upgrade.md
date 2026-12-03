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

## Job key drill (scripts/drill/job-key.sh), run 2026-12-03 on this branch (base fix/known-issues 3a9de317): FAILED at "Forgetting the compromised keys"
* Passed: setup, step-up refusal, planned rotation, the incident rotation, the newest key cannot be forgotten, keys 1 and 2 forgotten.
* Failed: the next job. The agent refused every job ("the job's signature does not verify with the server key this agent trusts"). Its log has no
  "trusts a new server job key" line for the incident key (generation 3), and after the forget says "trusts only one server job key now" naming
  generation 2, the compromised key just forgotten. So after the forget the agent trusts only key 2 while the server signs with key 3.
* Not caused by this branch (it does not touch jobkeys or the agent); not diagnosed. The earlier run in drills.md (before the later ADR-0057 work on
  fix/known-issues) passed. Needs its own look: how the agent follows the incident key and what the forget's trust statement carries.
* The drill's stack was torn down (project easyrmm and its device container only). No updater drill exists besides the VM test (updater/machinetest, not run).
