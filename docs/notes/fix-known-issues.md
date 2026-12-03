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
* The patching engine's statements key and key ring were first recorded as host steps; reversed in the next section.
* Proven where: unit and integration tests against a local PostgreSQL (jobkeys, remote, pki, tlsauthority, app HTTP, incidentapi, meshcentral), vitest (whole suite: 1327 passed). Not proven: on a real host (no restart through Docker's policy, no real MeshCentral restart on a key change, no real agents learning a second authority). The existing job key drill was not extended.
* Coverage floors added: tlsauthority 80 (measured 85.0), incidentapi 60 (measured 64.6 by unit tests alone; the app HTTP test adds the route paths).
* The items this section left undone are built in the next section.

## ADR-0057 slice 4, the host steps, in the console (ADR amended 2026-12-03, second time)
Changelog: no step of the job key incident guide is a host step any more.
* **The patching engine's credentials** (Settings > Job key, a new card): the statements key and the engine's key ring are replaced from the console. The console files a request (`enginecreds`, `/settings/incident/engine-credentials/{replace,rollback,finish}`, step-up, audit `patching.engine_credentials_*`); the host updater carries it out (`easyrmm-updater requests`, run by the new `easyrmm-updater-requests.path`/`.service`): it keeps `.env` and the old ring, writes a new key, recreates `server`, `easypatch-api`, `easypatch-worker`, puts the old ones back when they do not turn healthy, and reports in `<status dir>/engine-credentials.json`. Finish deletes the old copies; Roll back puts them back. `setup.sh` installs the units and the requests directory (mode 750, uid 65532); a confirmed upgrade installs the units from a newer bundle. Existing installs get them with their next upgrade; the card says so until then.
* **Updater side, note for ADR-0052**: the updater had no reader for the console's requests (feature 4b was never built, though the server already filed them). The reader is built (`updater/internal/host/requests.go`) and acts only on this kind; upgrade and rollback requests the server may file are removed with a warning.
* **EasyPatch agents and the authority**: the EasyRMM agent gives the EasyPatch agent the authority the engine's address is served with (every 5 minutes; registry value on Windows, `agent.conf` line on Linux) and restarts its service, and reports the fingerprint it holds (`patchAuthority`, `devices.patch_agent_authority`, migration 95202). The card counts them on the old and the new authority; they never hold up the switch. No hand repair.
* **Removing the old authority**: trust instructions carry `removeCerts` (fingerprints); the agent removes them only when every target chain verifies without them and never empties its CA file (`device_tls_trust.remove_certs`, migration 95201). Finish asks every agent that lists the old authority; the card counts who still lists it and can ask again (`/settings/incident/authority/remove`, audit `tls.authority_remove`). Also fixed: a trust widening that rewrote a CA file at the same path never made the running client load it again, and the agent reported the authorities it loaded at start, not at each heartbeat.
* **Cannot follow**: a device that is *Older* or *Not reporting* and has a failed agent update (`agent_updates.state = 'failed'`).
* Migrations: `95201_trust_remove_certs.sql`, `95202_patch_agent_authority.sql`.
* Proven where: Go unit tests (updater host: replace, finish, rollback, failure puts back, cut-short run, request reading and the unit install; enginecreds; incidentapi; agent trust removal; easypatch follow, conf file and probe; runner), integration tests against a local PostgreSQL (jobkeys states and patch authority, tlsauthority whole replacement with removal, tlstrust removal), vitest for the cards. The drill `scripts/drill/job-key.sh` covers the engine's credentials and the authority end to end on a real deployment with a real agent; its result is in docs/development/drills.md.
* Not proven: on Windows (the registry code in `authority_windows.go` and the Windows agent against a real EasyPatch agent), with a real EasyPatch agent (the drill uses a stand-in for its `agent.conf`, and no service restart happens in the container), the path unit under systemd (the drill runs `easyrmm-updater requests` itself), the updater's units on an upgraded host. *Cannot follow* is covered by the integration test, not the drill.
* Not done: the updater's request kinds for upgrade and rollback from the console (ADR-0052 feature 4b), and a one-step way to re-pin a device that trusts no key the server holds (it still runs a command on the computer, with Open terminal where remote access is connected).

## Coverage floors
* The last main CI run (rc.13) met every floor; none fell short. The thinnest was `server/internal/httpapi/hardwareapi` (90.0 on a 90 floor). Added its bad-id and no-access cases (100.0% measured against a local PostgreSQL) and raised its floor to 95.
* Next thinnest margins, for a later pass: easypatchapi 95.4/95, auth 85.5/85, agents 87.7/87, easypatch 90.7/90, agentsettings 90.8/90, agent/cmd/easyrmm-agent 75.9/75.
* Roadmap item 3 can stay until those have more margin.
