#!/usr/bin/env bash
# The Hyper-V console and guest remote desktop against real software (ADR-0104, WP-A5): the real server relay, the real guacd
# 1.6.0 container of deploy/docker-compose.yml on an isolated bridge, and a real RDP server (an xrdp container) behind a
# stand-in agent tunnel. It runs
#
#   1. the Go tests of the relay against that guacd (server/internal/hyperv/relay/realguacd_integration_test.go), and
#   2. the browser specs (web/e2e-hyperv): the dialogs, and the viewer drawing a real frame.
#
#   EASYRMM_TEST_DATABASE_URL  a PostgreSQL superuser URL (make test-db; required)
#   HVC_SUBNET, HVC_GATEWAY, HVC_GUACD   the guacd bridge (default 172.31.253.0/29, .1 and .2)
#   HVC_XRDP_PORT              where the RDP server is published on 127.0.0.1 (default 13389)
#   HVC_SKIP_GO=1             skip the Go tests (the first step) and go to the browser
#   any arguments             go to `playwright test` (a spec file or -g "<title>")
#   HVC_XRDP_IMAGE             the RDP server image (default scottyhardy/docker-remote-desktop@sha256:6d2e9cfdc7cbb5e42fdd5b5050481c0cc332cf6f0833a85dc28065f772588cb0; user ubuntu, password ubuntu)
#
# It starts three things with names of its own (a Docker network, guacd and the RDP server) and removes them when it ends. It runs
# no iptables, nft, ufw or firewall-cmd command: Docker makes its own network. Nothing here is for a production machine.
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
: "${EASYRMM_TEST_DATABASE_URL:?set EASYRMM_TEST_DATABASE_URL (make test-db prints it)}"
subnet=${HVC_SUBNET:-172.31.253.0/29}
gateway=${HVC_GATEWAY:-172.31.253.1}
guacd_ip=${HVC_GUACD:-172.31.253.2}
xrdp_port=${HVC_XRDP_PORT:-13389}
xrdp_image=${HVC_XRDP_IMAGE:-scottyhardy/docker-remote-desktop@sha256:6d2e9cfdc7cbb5e42fdd5b5050481c0cc332cf6f0833a85dc28065f772588cb0}
tag=hvc-$$
net=$tag-net
guacd=$tag-guacd
xrdp=$tag-xrdp
harness_dir=$root/web/e2e-hyperv/.harness
harness_pid=

# The image the product runs, read from the compose file so this never tests another one.
image=$(sed -n 's#^[[:space:]]*image:[[:space:]]*\(guacamole/guacd:[^[:space:]]*\).*#\1#p' "$root/deploy/docker-compose.yml" | head -n 1)
[ -n "$image" ] || { echo "hyperv-console: no guacd image in deploy/docker-compose.yml" >&2; exit 1; }

cleanup() {
  touch "$harness_dir/stop" 2> /dev/null || true
  if [ -n "$harness_pid" ]; then
    wait "$harness_pid" 2> /dev/null || true
  fi
  docker rm -f "$guacd" "$xrdp" > /dev/null 2>&1 || true
  docker network rm "$net" > /dev/null 2>&1 || true
  rm -rf "$harness_dir"
}
trap cleanup EXIT

waitfor() { # waitfor <seconds> <command...>
  local n=$1
  shift
  until "$@" > /dev/null 2>&1; do
    n=$((n - 1))
    [ "$n" -gt 0 ] || return 1
    sleep 1
  done
}
tcp() { timeout 2 bash -c "echo > /dev/tcp/$1/$2"; }

docker network create --internal --subnet "$subnet" --gateway "$gateway" "$net" > /dev/null
# The same hardening and command as deploy/docker-compose.yml (not the image's entrypoint, which binds every address).
docker run -d --name "$guacd" --network "$net" --ip "$guacd_ip" --user 1000:1000 \
  --entrypoint /opt/guacamole/sbin/guacd --read-only \
  --tmpfs /home/guacd:size=16m,mode=0700,uid=1000,gid=1000 --tmpfs /tmp:size=16m,mode=1777 \
  --cap-drop ALL --security-opt no-new-privileges:true --pids-limit 256 --memory 512m \
  "$image" -f -b "$guacd_ip" -l 4822 -L info > /dev/null
docker run -d --name "$xrdp" --shm-size 512m -p "127.0.0.1:$xrdp_port:3389" "$xrdp_image" > /dev/null
waitfor 30 tcp "$guacd_ip" 4822 || { echo "hyperv-console: guacd did not start" >&2; exit 1; }
waitfor 60 tcp 127.0.0.1 "$xrdp_port" || { echo "hyperv-console: the RDP server did not start" >&2; exit 1; }
sleep 5 # xrdp creates its first session slowly after the port opens

export EASYRMM_TEST_REAL_GUACD=1
export EASYRMM_TEST_GUACD_ADDRESS=$guacd_ip
export EASYRMM_TEST_GUACD_GATEWAY=$gateway
export EASYRMM_TEST_XRDP=127.0.0.1:$xrdp_port
export GOTMPDIR=${GOTMPDIR:-/var/tmp/gotmp-hvconsole}
mkdir -p "$GOTMPDIR"

if [ -z "${HVC_SKIP_GO:-}" ]; then
  echo "== the relay against the real guacd"
  (cd "$root/server" && go test -tags integration -count=1 -v -run 'TestRealGuacdGuestRDPDrawsAFrame|TestRealGuacdConsoleSendsThePreConnectionBlob' ./internal/hyperv/relay/)
fi

echo "== the browser"
rm -rf "$harness_dir"
mkdir -p "$harness_dir"
(cd "$root/server" && EASYRMM_TEST_HARNESS_DIR=$harness_dir go test -tags integration -count=1 -v -timeout 20m -run 'TestRealGuacdHarnessForTheBrowser' ./internal/hyperv/relay/) &
harness_pid=$!
waitfor 120 test -e "$harness_dir/ready" || { echo "hyperv-console: the relay harness did not start" >&2; exit 1; }
cd "$root/web"
[ -d dist ] || npm run build
npx playwright test -c playwright.hypervconsole.config.ts "$@"
