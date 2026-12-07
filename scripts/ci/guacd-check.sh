#!/usr/bin/env bash
# Checks the guacd service of deploy/docker-compose.yml as it is deployed
# (ADR-0104): started by Compose from the real file, then looked at from
# outside and from inside.
#
#   scripts/ci/guacd-check.sh
#
# Needs Docker with Compose, jq and python3. Settings (all optional):
#   GUACD_CHECK_SUBNET, _GATEWAY, _ADDRESS  the network to test on, when the
#                                           default meets one on this machine.
# It starts only guacd and a probe container, in a Compose project of its own
# (easyrmm-guacdtest), and removes both; it touches no iptables or nft rule.
# shellcheck disable=SC2015 # pass never fails, so A && pass || fail is if-then-else here
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
project=easyrmm-guacdtest
subnet=${GUACD_CHECK_SUBNET:-172.31.254.0/29}
gateway=${GUACD_CHECK_GATEWAY:-172.31.254.1}
address=${GUACD_CHECK_ADDRESS:-172.31.254.2}
work=$(mktemp -d)
failed=0

fail() {
  echo "FAIL: $*" >&2
  failed=1
}
pass() { echo "ok: $*"; }

# Compose reads the whole file, so every setting it requires gets a value.
env_file=$work/env
cp "$root/deploy/.env.example" "$env_file"
{
  echo "POSTGRES_PASSWORD=x"
  echo "EASYRMM_DB_OWNER_PASSWORD=x"
  echo "EASYRMM_DB_APP_PASSWORD=x"
  echo "EASYRMM_SECRET_KEY=x"
  echo "EASYRMM_PUBLIC_URL=https://rmm.example.com"
  echo "EASYRMM_GUACD_SUBNET=$subnet"
  echo "EASYRMM_GUACD_GATEWAY=$gateway"
  echo "EASYRMM_GUACD_ADDRESS=$address"
} >> "$env_file"

compose() {
  docker compose -p "$project" -f "$root/deploy/docker-compose.yml" --env-file "$env_file" "$@"
}
cleanup() {
  compose down --volumes --remove-orphans > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

image=$(compose config --format json | jq -r '.services.guacd.image')
echo "guacd image: $image"
compose up -d --wait guacd
cid=$(compose ps -q guacd)
net=${project}_guacd

# --- Hardening: what Docker was told ------------------------------------
inspect() { docker inspect "$cid" --format "$1"; }
[ "$(inspect '{{.HostConfig.ReadonlyRootfs}}')" = true ] && pass "root file system read-only" || fail "root file system is writable"
[ "$(inspect '{{.Config.User}}')" = "1000:1000" ] && pass "runs as 1000:1000" || fail "does not run as 1000:1000"
[ "$(docker exec "$cid" id -u)" != 0 ] && pass "the process is not root" || fail "the process is root"
inspect '{{json .HostConfig.CapDrop}}' | jq -e 'index("ALL")' > /dev/null && pass "cap_drop ALL" || fail "capabilities not dropped"
inspect '{{json .HostConfig.CapAdd}}' | jq -e '. == null or . == []' > /dev/null && pass "no capability added" || fail "a capability is added"
inspect '{{json .HostConfig.SecurityOpt}}' | jq -e 'index("no-new-privileges:true")' > /dev/null && pass "no-new-privileges" || fail "no-new-privileges is not set"
inspect '{{json .HostConfig.Tmpfs}}' | jq -e 'has("/home/guacd")' > /dev/null && pass "tmpfs /home/guacd" || fail "no tmpfs /home/guacd"
[ "$(inspect '{{.HostConfig.Privileged}}')" = false ] && pass "not privileged" || fail "privileged"
[ "$(inspect '{{.HostConfig.PidsLimit}}')" -gt 0 ] && pass "pids limit set" || fail "no pids limit"
[ "$(inspect '{{.HostConfig.Memory}}')" -gt 0 ] && pass "memory limit set" || fail "no memory limit"
inspect '{{json .HostConfig.Ulimits}}' | jq -e 'any(.[]; .Name == "core" and .Soft == 0 and .Hard == 0)' > /dev/null && pass "core dumps off" || fail "core dumps are not off"
inspect '{{json .HostConfig.PortBindings}}' | jq -e '. == {} or . == null' > /dev/null && pass "no published port" || fail "a port is published"
inspect '{{json .NetworkSettings.Ports}}' | jq -e 'all(.[]; . == null)' > /dev/null && pass "no host port bound" || fail "a host port is bound"
[ "$(inspect '{{.HostConfig.NetworkMode}}')" = "$net" ] && pass "on its own network ($net) only" || fail "network mode is not $net"
inspect '{{json .NetworkSettings.Networks}}' | jq -e --arg n "$net" 'keys == [$n]' > /dev/null || fail "attached to another network"
[ "$(docker network inspect "$net" --format '{{.Internal}}')" = true ] && pass "the network is internal" || fail "the network is not internal"
docker exec -u 0 "$cid" sh -c 'touch /opt/x 2>&1; true' | grep -q 'Read-only' && pass "cannot write to the root file system" || fail "wrote to the root file system"
docker exec "$cid" sh -c 'touch /home/guacd/x' && pass "can write to /home/guacd" || fail "cannot write to /home/guacd"

# --- The listening socket, not the configuration -------------------------
# Docker's embedded resolver (127.0.0.11) is not guacd's.
sockets=$(docker exec "$cid" netstat -ltn | awk '$1 ~ /^tcp/ && $4 !~ /^127\.0\.0\.11:/ { print $4 }')
echo "listening: $(echo "$sockets" | tr '\n' ' ')"
[ "$sockets" = "$address:4822" ] && pass "the one listener is $address:4822" || fail "listeners are not exactly $address:4822"
docker exec "$cid" nc -z -w 3 127.0.0.1 4822 2> /dev/null && fail "answers on its loopback" || pass "nothing on its loopback"

# --- Reachable from the bridge only ---------------------------------------
probe() { docker run --rm --network "$1" --entrypoint nc "$image" "${@:2}"; }
probe "$net" -z -w 5 "$address" 4822 && pass "a container on the guacd network reaches it" || fail "a container on the guacd network cannot reach it"
nc -z -w 5 "$address" 4822 && pass "the host reaches it (the server's path)" || fail "the host cannot reach it"
# Docker's own isolation keeps another bridge out. A program on the host's
# network is the host: it is the server's place, and the one reader of this
# port is the server.
if probe bridge -z -w 4 "$address" 4822 2> /dev/null; then
  fail "a container on another bridge reaches it"
else
  pass "a container on another bridge does not"
fi

# --- No egress ---------------------------------------------------------------
for target in "1.1.1.1 443" "8.8.8.8 53"; do
  # shellcheck disable=SC2086 # host and port, two words
  if docker exec "$cid" nc -z -w 4 $target 2> /dev/null; then
    fail "guacd reaches $target"
  else
    pass "guacd cannot reach $target"
  fi
done
lan=$(ip -4 route get 1.1.1.1 2> /dev/null | sed -n 's/.* src \([0-9.]*\).*/\1/p' | head -n 1)
if [ -n "$lan" ] && [ "$lan" != "$gateway" ]; then
  if docker exec "$cid" nc -z -w 4 "$lan" 22 2> /dev/null; then
    fail "guacd reaches the host's LAN address $lan"
  else
    pass "guacd cannot reach the host's LAN address $lan"
  fi
fi
probe "$net" -z -w 4 1.1.1.1 443 2> /dev/null && fail "a container on the guacd network reaches the internet" || pass "the network has no route out"

# --- Handshake against a fake RDP server on the gateway --------------------
python3 -I "$root/scripts/ci/guacd_handshake.py" "$address" "$gateway" && pass "handshake with the pre-connection blob" || fail "the handshake failed"
compose logs guacd 2>&1 | tail -n 15

if [ "$failed" != 0 ]; then
  echo "guacd checks FAILED" >&2
  exit 1
fi
echo "guacd checks passed"
