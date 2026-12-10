#!/usr/bin/env bash
# The Remote Desktop gateway against a real RDP client and a real RDP server (ADR-0107, plan 14.3): FreeRDP 3 under Xvfb opens the
# signed .rdp file through the server's TLS edge; an in-process agent (the real hvrelay.Manager) relays to an xrdp container.
# It runs server/internal/hyperv/relay/rdgw_freerdp_integration_test.go.
#
#   EASYRMM_TEST_DATABASE_URL  a PostgreSQL superuser URL (make test-db; required)
#   RDGW_XRDP_PORT             where the RDP server is published on 127.0.0.1 (default 13390)
#   RDGW_XRDP_IMAGE            the RDP server image, by digest (user ubuntu, password ubuntu)
#   any arguments              go to `go test` (for example -run TestRdgwPCBBehindTheAgentGuard)
#
# It needs xfreerdp3 (FreeRDP 3), Xvfb and xdotool on the PATH, and starts one container with a name of its own and removes it
# when it ends. It runs no iptables, nft, ufw or firewall-cmd command: Docker publishes the port by itself.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
: "${EASYRMM_TEST_DATABASE_URL:?set EASYRMM_TEST_DATABASE_URL (make test-db prints it)}"
port=${RDGW_XRDP_PORT:-13390}
image=${RDGW_XRDP_IMAGE:-scottyhardy/docker-remote-desktop@sha256:6d2e9cfdc7cbb5e42fdd5b5050481c0cc332cf6f0833a85dc28065f772588cb0}
name=rdgwci-xrdp

cleanup() { docker rm -f "$name" > /dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup

for tool in Xvfb xdotool "${EASYRMM_RDGW_FREERDP:-xfreerdp3}"; do
  command -v "$tool" > /dev/null || {
    echo "rdgw-e2e: $tool is not installed" >&2
    exit 1
  }
done

docker run -d --name "$name" --shm-size 512m -p "127.0.0.1:$port:3389" "$image" > /dev/null
n=60
until timeout 2 bash -c "echo > /dev/tcp/127.0.0.1/$port" > /dev/null 2>&1; do
  n=$((n - 1))
  if [ "$n" -le 0 ]; then
    echo "rdgw-e2e: the RDP server did not start" >&2
    docker logs "$name" >&2 || true
    exit 1
  fi
  sleep 1
done
sleep 5 # xrdp creates its first session slowly after the port opens

cd "$root"
EASYRMM_RDGW_E2E=1 EASYRMM_RDGW_XRDP="127.0.0.1:$port" EASYRMM_RDGW_XRDP_CONTAINER="$name" \
  go test -tags integration -count=1 -timeout 15m -v -run 'TestRdgw' ./server/internal/hyperv/relay/ "$@"
