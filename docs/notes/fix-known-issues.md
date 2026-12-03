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
