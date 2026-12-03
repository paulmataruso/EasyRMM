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
* Not done (ADR-0057 still lists them): the devices' states on the page, the re-pin helper, and the host commands for replacing the authority, MeshCentral's keys and the patching engine's credentials; the guide says so.

## Coverage floors
* The last main CI run (rc.13) met every floor; none fell short. The thinnest was `server/internal/httpapi/hardwareapi` (90.0 on a 90 floor). Added its bad-id and no-access cases (100.0% measured against a local PostgreSQL) and raised its floor to 95.
* Next thinnest margins, for a later pass: easypatchapi 95.4/95, auth 85.5/85, agents 87.7/87, easypatch 90.7/90, agentsettings 90.8/90, agent/cmd/easyrmm-agent 75.9/75.
* Roadmap item 3 can stay until those have more margin.
