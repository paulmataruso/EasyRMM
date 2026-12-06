# WP-A1: the guacd service (feat/hyperv-guacd)

## For the changelog
- New compose service `guacd` (Apache Guacamole server 1.6.0, FreeRDP 2.11.7), the Hyper-V console gateway (ADR-0104).
  Own `internal: true` bridge (`guacd`), no route out, no published port, no host networking. Read-only root, user 1000:1000,
  `cap_drop: ALL`, `no-new-privileges`, tmpfs `/home/guacd` and `/tmp`, pids 256, memory 512m, core dumps off.
- The image's entrypoint script binds every address, so the service overrides it: `guacd -f -b <EASYRMM_GUACD_ADDRESS> -l 4822`.
- Image: `guacamole/guacd:1.6.0@sha256:8974eaa9...` (the multi-arch index). Checked before pinning: the build lists the `security`
  and `preconnection-blob` arguments, logs "Security mode: Hyper-V / VMConnect", and sends the PDU (see the CI job).
- `.env`: `EASYRMM_GUACD_SUBNET`, `_GATEWAY`, `_ADDRESS`. `setup.sh` (install and `--upgrade`) picks the first free /29 of
  172.31.254, 172.30.254, 172.29.254, 172.28.254, 10.254.254, 10.253.254, 192.168.254 that meets no host route, address or other
  Docker network; a value already in `.env` is kept; none free is a refusal that says what to set. Compose defaults match the
  first candidate, so an `.env` that predates the settings still starts.
- Dependabot: the `/deploy` docker entry already covers the image; guacd is held to patch updates (a new minor carries a new FreeRDP).
- Upgrade guide: a section in `docs/operations/upgrading.md`; the usual in-place `setup.sh --upgrade` + `up -d`, nothing replaced by hand.
  The release manifest and the updater list the image from the compose file (digest-pinned), so it is pulled and verified like the others.

## Proven here (dev machine, Docker 29.9.3, real compose file)
`scripts/ci/guacd-check.sh` passes: every hardening flag; the one listening socket is `172.31.254.2:4822` (not 0.0.0.0, nothing on
loopback); reachable from a container on its network and from the host, not from a container on another bridge; no route to
1.1.1.1:443, 8.8.8.8:53, the host's LAN address; a handshake (`select rdp`, `args`, `connect` with `security=vmconnect` and
`preconnection-blob`) gets `ready`, and the fake RDP server on the gateway receives guacd's first PDU from guacd's address with the
GUID as UTF-16LE. `setup-guacd_test.sh` (fake `ip` and `docker`) passes; the other setup script tests, `server/internal/config` and
`updater/...` pass; `shellcheck` clean. No iptables/nft/ufw command was run.

## Departures from the plan
- The plan says "listener on the bridge gateway": the **host**, not guacd, owns the gateway address. guacd binds its own address
  (`.2`), the server's one-shot listener (WP-A2) binds the gateway (`.1`). The server needs both addresses: it reads
  `EASYRMM_GUACD_ADDRESS` and `EASYRMM_GUACD_GATEWAY`. I did not add them to the `server` service's `environment` (the server package
  owns its config); WP-A2 adds them and the Go side.
- "Reachable only from the bridge": guacd's 4822 is unauthenticated, and the host itself is on the bridge, so any root or local
  process on the host can reach it. Another Docker network cannot (Docker's own isolation, tested). A host-network container
  (all the other services) can, as the host. Accepted, as R-A5.
- The image's health check asks 127.0.0.1, where guacd does not listen; the service has its own (`nc -z <address> 4822`).
- `TestComposeListeners` (`server/internal/config/compose_test.go`) now allows guacd as the one service on a bridge, and checks it is
  alone on an internal network and names no 0.0.0.0.
- `setup-guacd_test.sh` and the CI job `guacd` (ci.yml, added to `result`'s needs) are new. The job runs on `ubuntu-24.04`; not yet
  run on GitHub.
- `THIRD_PARTY_NOTICES.md` and `docs/architecture/network.md` updated.
- Merge note: merging `feat/hyperv-access-adr` onto main conflicted in `docs/architecture/adr/README.md` (kept both rows) and
  `scripts/ci/check-coverage.sh` (kept main's `hypervapi 80` and added `internal/hvaccess 90`).

## Not done
- A custom seccomp profile (default only; spike S-A4 left it out).
- The CI job on GitHub; the compose service on the real release (S-A2 repeated on the release, in the proofs).
- Docker `internal` network behaviour on a host with a firewall that blocks container-to-host (INPUT): not tested; the console
  then fails with `no_host_path`. Worth a line in the operator page when WP-A2 lands.
