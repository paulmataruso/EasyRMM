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

## Built (second pass, 2026-12-03)
Changelog: **Forgetting a job key now waits for the devices.** The server refuses to forget a key while a device trusts it and has not
reported the newest key yet (or never reported, and was given it at enrollment), and says how many; the console offers "Forget it anyway", the
host `job-key forget --strand-devices`. Before, forgetting the compromised keys right after an incident rotation could leave an agent with
only a key the server no longer signs with, so every job was refused until each agent was re-pinned by hand. **Roll back** is refused (and
greyed out, with the reason) when agents moved to a job key, name or certificate authority made after the backup; the host's
`easyrmm-updater rollback --strand-agents` overrides it and records what it strands. ADR-0052's rollback guards are built.

* Job key drill failure, diagnosed: not a protocol bug. After the incident rotation the agent (trusting keys 1 and 2) is first cut over to key 2
  (the server's rule 3), signed jobs with key 2 meanwhile, and gets the hand-over to key 3 (signed with key 2) at its next heartbeat. The
  drill passed "a job ran" and forgot keys 1 and 2 at once, deleting the seed of the only key that could sign the hand-over to key 3. The server
  then signed with key 3, the agent trusted only key 2. The same ring code is on `origin/main` (rc.13, ADR-0057 slices 1 to 3): an operator who
  forgot the leaked keys right after the rotation, before the Devices card showed the agents as Current, would have stranded them. Fixed at the
  server (`jobkeys.Forget` guard) and in the drill (it waits for Current before forgetting), and the operations guide says so.
* Tests that fail without the fix: `TestAnAgentFollowsAnIncidentRotationAndForgetWaitsForIt` (real `trust.KeyStore` against the real ring and
  database), `TestForgetCountsADeviceThatNeverReported`, the stranded case in `TestForgetNeverTheNewestAndCountsWhatItLeavesNeedingRepinning`,
  and the vitest "refuses to forget a key while devices would be stranded".
* Rollback guards (updater/internal/host/guards.go): the backup records `{jobKeyGeneration, moveGeneration, authorityGeneration}` read at step 3;
  `rollback` holds the server, reads the live values and refuses; `status.json` carries the record; the server compares it with its live values
  for the page and refuses a request with 409 `updater_rollback_strands_agents`. A third value, the certificate authority, was added to the
  ADR: the settings row `tls.internal_ca.generation`, set by the switch (no migration).

## Built (third pass, 2026-12-04, branch feat/upgrade-guards)
Changelog: **A rollback now waits for other servers and takes the database's locks.** After it holds the server it waits up to 30 seconds for
every other server sharing the database (seen in the last two minutes) to report that it is held, and refuses while one (or a server from before
the job key ring) is not. It then reads the guards' values inside the job key ring's and the name move's advisory locks. ADR-0052 "Rollback
guards, steps 2 and 3, as built".
* The integration test caught a real bug: a `CASE WHEN to_regclass(..)` still plans the missing table; the updater now checks the table first.
* Tests that fail without the change: unit `TestRollbackWaitsForOtherServersToBeHeld`, `TestRollbackCountsServersAgainInsideTheLocks`,
  `TestTheLockedReadTakesTheRingLockThenTheMoveLock`; integration `TestServersNotHeldSQL`, `TestReadGuardsLockedSQL` (a held ring or move lock
  times the read out; unlocked reads do not wait); the lock numbers are pinned in both modules.
* Coverage: `updater/internal/host` 86.3% (floor 80), with the integration tests.

## Not done
* A real upgrade from the console on a real host with the path unit under systemd.
* No rollback was run on a real host, nor with two servers sharing one database; the SQL ran against the real schema (integration tests).
* No advisory lock between two upgrades: the updater's lock file covers one host, goose locks migrations (see the ADR); two hosts are outside it.

## Job key drill (scripts/drill/job-key.sh), run 2026-12-03 on this branch (base fix/known-issues 3a9de317): FAILED at "Forgetting the compromised keys"
* Passed: setup, step-up refusal, planned rotation, the incident rotation, the newest key cannot be forgotten, keys 1 and 2 forgotten.
* Failed: the next job. The agent refused every job ("the job's signature does not verify with the server key this agent trusts"). Its log has no
  "trusts a new server job key" line for the incident key (generation 3), and after the forget says "trusts only one server job key now" naming
  generation 2, the compromised key just forgotten. So after the forget the agent trusts only key 2 while the server signs with key 3.
* Cause found, see above (it is the forget happening before the agent had the incident key; the earlier drill run passed by timing).
* No updater drill exists besides the VM test (updater/machinetest, not run).

## Job key drill, after the fix
`scripts/drill/job-key.sh` PASSED end to end on 2026-12-03 (all seven steps, with a real agent in a Debian container, including the engine's
credentials and the certificate authority, which had never run before). It needed three drill fixes besides the forget wait: agents connect by a DNS
name (`DRILL_NAME`, default `rmm.drill.test`, `--tls-mode internal`), because trust instructions are for DNS names and the CA step failed on the
IP address with "trust instruction is malformed: origin"; a new sign-in before the engine step's "no step-up" check (a step-up lasts five minutes); and
the audit checks ask for the action family and pick the names, since a filter matches whole dotted names.
