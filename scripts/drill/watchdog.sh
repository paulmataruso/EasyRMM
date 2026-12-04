#!/usr/bin/env bash
# Host watchdog drill (ADR-0097): a service of a disposable Compose project
# turns unhealthy, and the real watchdog (real Docker, a fake clock) waits its
# three minutes and restarts it with `docker compose restart`, leaves the
# project's other service alone, and writes the status the console reads.
#
#   scripts/drill/watchdog.sh
#
# The project has a random name (easyrmm-wdrill-XXXX), uses no port, and the
# watchdog looks only at that project's containers in its own directory, so it
# touches no other stack on the host. Nothing is rebooted: the drill replaces
# the watchdog's mount, disk and reboot parts. Needs Docker Compose, Go and the
# busybox image (it is pulled). Run on the machine that has Docker; no root.
set -Eeuo pipefail
cd "$(dirname "$0")/../.."
command -v docker >/dev/null || { echo "missing docker" >&2; exit 1; }
command -v go >/dev/null || { echo "missing go" >&2; exit 1; }
go test -tags drill -run TestDrillWatchdog -count=1 -v ./updater/internal/host
