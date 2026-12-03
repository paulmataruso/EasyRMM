# fix/known-issues

## Roadmap lines to remove (Known issues)
* Logs tab orders entries out of time order: already fixed (00046), stale line.
* Recovery diagnostics not in the Logs tab: already fixed (00047), stale line.
* MeshAgent writes no log: observed records plus MeshCentral's connect/disconnect events exist; limit recorded in ADR-0069.
* Two flaky CI tests: root causes found and fixed (below).

## Flaky tests, root causes
* Rocky Linux 8 container check-in (`TestCheckInContainers/rockylinux/rockylinux:8`, run 46361709475): the test kills `rpm -e tzdata` mid-removal. When the kill lands while rpm holds one of the Berkeley DB environment's locks, the next `rpm -q rpm` waits for it for ever and ignores TERM, so `timeout 30` never ended it (the process list shows it alive after 2 minutes). The test now uses `timeout -k 5` as the script does, clears `__db.*` as the script does and retries the kill.
* AIDE baseline in the VM tests: `waitAIDE` used `systemctl is-active --quiet`, which is non-zero for "activating", the state of a running oneshot unit. The wait ended at once with the build running and the check said "being built". It now counts active, activating and reloading, as the script's `unit_active` does.
Both proven by reading logs and code; not re-run (needs Docker/KVM VMs for full runs).

## ADR-0057 slice 4 (the job key alone)
* `scripts/drill/job-key.sh` and `docs/operations/job-key-incident.md` (console only); ADR-0057 status and the ADR index updated; drills.md has the section and a run.
* Proven: the drill ran to the end on this machine (Docker, a real agent in a Debian container): a change without step-up refused, planned rotation with the agent reporting, finish refused, rotation for a leak, the same agent running jobs signed with the new key, forgetting the old keys, audit chain and records.
* Not done at that commit: the devices' states, the re-pin helper, and replacing the authority, MeshCentral's keys and the patching engine's credentials. Built after it, below.

## ADR-0057 slice 4, the rest, in the console (ADR amended 2026-12-03)
Changelog: Settings > Job key now has a Devices card (counts by state, offline counts, list per state), a Signing key card on a device's page with the `trust-key` command and Open terminal (the re-pin helper), a *MeshCentral's keys* card (replace, finish, roll back, apply again) and a *certificate authority* card (make a new authority, ask the agents again, switch, switch anyway, roll back, finish). Each change needs a step-up and writes an audit record (`remote.keys_replace|finish|rollback`, `tls.authority_begin|switch|rollback|finish`).
* Devices' states: `jobkeys/states.go` (`classify`, `DeviceStates`, `Repin`); API `GET /settings/job-key` (`deviceStates`), `GET /settings/job-key/devices?state=`, `GET /devices/{id}/job-key`.
* MeshCentral's keys: `remote/rekey.go` (`Replacer`), `SetLoginKey` on the control client, file downloader and session service, `/settings/incident/remote-keys/*`. Old pair kept sealed as `meshcentral.secrets.previous` until finish or rollback; a failed config write leaves the new keys saved and Apply retries; other servers follow in 30 s.
* Certificate authority: `pki/replace.go` (pending and retired rows, advisory lock), `tlsauthority` service, `/settings/incident/authority/*`. Agents learn the new authority through ADR-0055's trust instruction; the switch makes the server stop with SIGTERM two seconds after answering and relies on the restart policy. No migration was needed (settings rows).
* Decision recorded: the patching engine's statements key and key ring stay host steps (the server holds neither `.env` nor the engine's volume); the guide names them with the reason.
* Proven where: unit and integration tests against a local PostgreSQL (jobkeys, remote, pki, tlsauthority, app HTTP, incidentapi, meshcentral), vitest (whole suite: 1327 passed). Not proven: on a real host (no restart through Docker's policy, no real MeshCentral restart on a key change, no real agents learning a second authority). The existing job key drill was not extended.
* Coverage floors added: tlsauthority 80 (measured 85.0), incidentapi 60 (measured 64.6 by unit tests alone; the app HTTP test adds the route paths).
* Not done: removing the old authority from agents' trust (the trust instruction only adds; needs an agent change and a column); EasyPatch agents' part of the authority replacement (not counted, repaired by hand); a *Cannot follow* device state; replacing the patching engine's credentials from the console (needs the host updater taught a request kind, or an engine that accepts a second key); the drill for these steps.

## Coverage floors
* The last main CI run (rc.13) met every floor; none fell short. The thinnest was `server/internal/httpapi/hardwareapi` (90.0 on a 90 floor). Added its bad-id and no-access cases (100.0% measured against a local PostgreSQL) and raised its floor to 95.
* Next thinnest margins, for a later pass: easypatchapi 95.4/95, auth 85.5/85, agents 87.7/87, easypatch 90.7/90, agentsettings 90.8/90, agent/cmd/easyrmm-agent 75.9/75.
* Roadmap item 3 can stay until those have more margin.
