#!/usr/bin/env bash
# The bundle test (make e2e-bundle; CI's "Bundle end to end" job; ADR-0043):
# EasyRMM with its patching engine, brought up from deploy/docker-compose.yml
# itself on host networking, as an IP-addressed install with EasyRMM's own
# certificate authority.
#
#  1. The deployment tree a release ships (scripts/release/deploy-tree.sh) is
#     set up with setup.sh, for https://127.0.0.1 and, by IP access, also
#     127.0.0.3, prepared again with
#     setup.sh --upgrade as a release's bundle runs it, and
#     brought up with images built from this checkout: EasyRMM's server, and
#     EasyPatch's server carrying Linux agent packages signed with a key made
#     for the run.
#  2. Nothing but the edge (:80, :443 and MeshCentral's :4443) listens beyond
#     loopback.
#  3. A Debian machine with systemd as init runs on the host's network, with
#     one package source: a local repository offering easyrmm-e2e-demo 1.1.0
#     over the installed 1.0.0 (scripts/e2e/bundle-host/).
#  4. Playwright (web/playwright.bundle.config.ts) makes the first account on
#     the first-run page, runs the console's install command on the machine,
#     installs the EasyPatch agent through EasyRMM, scans, and installs the
#     update; signed in on 127.0.0.3, it opens a terminal session, which runs
#     on that address's MeshCentral origin.
#  5. The engine on loopback refuses missing, forged, expired, replayed and
#     out-of-scope statements, and the edge does not reach its API
#     (server/internal/easypatch/bundle_test.go).
#  6. Mail (ADR-0053): Mailpit, a real SMTP server, listens on loopback; the
#     story sets it as the mail server in the console, over plain SMTP, and
#     reads what arrives through its API: the console's test message, an
#     invitation, and the patching engine's email, which follows the change
#     without a restart.
#  7. The updater's hold (ADR-0052): setup.sh --upgrade made its status
#     directory, root's with mode 755; the server and the engine's worker
#     mount it read-only and, as their own users, see the hold file; a
#     server started held is healthy for `docker compose up --wait` while
#     its edge answers 503, until the hold file goes.
#  8. The log store's ballast (ADR-0060): setup.sh writes 2 GiB of random data
#     in the logs root when there is room above the floor, writes it again
#     after it was deleted, and otherwise warns and goes on; an upgrade never
#     fails over it.
#  9. Receivers for forwarded logs (scripts/e2e/logreceiver): a syslog receiver
#     over TLS (RFC 5425, octet counting) on loopback, one in a network
#     namespace of its own joined by a veth pair, and a webhook receiver that
#     takes a burst; each is shown to record what is sent to it, and their
#     addresses and files are handed to the story.
#
# Needs Docker, Go, the .NET SDK (for the test agent packages), Playwright's
# Chromium (npx playwright install chromium in web/), root or sudo, and ports
# 80, 443 and 4443 free. Where another program holds 443 on an address of its
# own (GitHub's proxy on 127.0.0.2, scripts/ci/edge-listen.sh), the server
# listens on 127.0.0.1 only and iptables sends 127.0.0.3 there. Prebuilt
# images can be given with
# EASYRMM_BUNDLE_SERVER_IMAGE and EASYRMM_BUNDLE_ENGINE_IMAGE (the engine's
# must carry agent packages). Keys, passwords and tokens are made for the run
# and never printed; everything is removed afterwards, also on failure.
set -euo pipefail
# .NET's build servers (MSBuild nodes, the compiler server) outlive a build
# and keep every file descriptor the caller passed down open, such as a lock
# held around this test. This run starts none.
export MSBUILDDISABLENODEREUSE=1 DOTNET_CLI_USE_MSBUILD_SERVER=0 UseSharedCompilation=false

root=$(cd "$(dirname "$0")/../.." && pwd)
project=easyrmm-e2e-bundle
host=$project-linux
hostname=bundle-linux-01
public=https://127.0.0.1
# A second address of the server's (IP access, ADR-0016): a session started
# there runs on its own MeshCentral origin, https://127.0.0.3:4443. Not
# 127.0.0.2, where some GitHub runners have a listener of their own.
second=https://127.0.0.3
# The iptables rule that stands in for the wildcard listener, once added.
forward=()
server_image=${EASYRMM_BUNDLE_SERVER_IMAGE:-$project/easyrmm-server:local}
engine_image=${EASYRMM_BUNDLE_ENGINE_IMAGE:-$project/easypatch-server:local}
host_image=$project/linux:local
mailpit=$project-mailpit
mailpit_image=${MAILPIT_IMAGE:-$(make -s -C "$root" print-mailpit-image)}
mailpit_smtp=127.0.0.1:11025
mailpit_api=127.0.0.1:11080
work=$(mktemp -d)
deploy=$work/easyrmm/deploy
# The log receivers (ADR-0060): on loopback, and in a namespace of its own.
syslog_addr=127.0.0.1:16514
syslog_ns_addr=10.99.0.2:16515
webhook_addr=127.0.0.1:16580
netns=$project-ns
veth_host=e2eb-h
receivers=()
up=false

as_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}
compose() {
  (cd "$deploy" && as_root docker compose -p "$project" "$@")
}

cleanup() {
  status=$?
  set +e
  if [ "$status" -ne 0 ]; then
    if [ "$up" = true ]; then
      echo "--- listeners and containers (who holds 443) ---" >&2
      as_root ss -ltnp >&2 || true
      docker ps -a --format '{{.Names}} {{.Status}} {{.Ports}}' >&2 || true
      compose ps -a >&2
      for service in server easypatch-api easypatch-worker easypatch-migrate meshcentral; do
        echo "--- $service log (last 60 lines) ---" >&2
        compose logs --no-color --tail 60 "$service" >&2
      done
    fi
    if docker inspect "$host" > /dev/null 2>&1; then
      for unit in easyrmm-agent easypatch-agent; do
        echo "--- $unit on the machine (last 60 lines) ---" >&2
        docker exec "$host" journalctl -u "$unit" --no-pager -n 60 >&2
      done
    fi
  fi
  if [ "$status" -ne 0 ] && docker inspect "$mailpit" > /dev/null 2>&1; then
    echo "--- Mailpit (last 30 lines) ---" >&2
    docker logs --tail 30 "$mailpit" >&2
  fi
  docker rm -f -v "$host" "$mailpit" > /dev/null 2>&1
  [ "${#forward[@]}" -eq 0 ] || as_root iptables -t nat -D OUTPUT "${forward[@]}"
  for pid in "${receivers[@]}"; do as_root kill "$pid" > /dev/null 2>&1; done
  as_root ip netns del "$netns" > /dev/null 2>&1
  as_root ip link del "$veth_host" > /dev/null 2>&1
  [ "$up" = true ] && compose down -v --remove-orphans > /dev/null 2>&1
  as_root rm -rf "$work"
  exit "$status"
}
trap cleanup EXIT

for tool in docker go curl openssl ss npx make ip; do
  command -v "$tool" > /dev/null || { echo "$tool is required" >&2; exit 1; }
done
# The edge's ports, the loopback ports of the deployment's programs, and
# Mailpit's. 80: any address counts. 443: see the forwarding below.
https_listen=$("$root/scripts/ci/edge-listen.sh")
for port in 4443 15432 14430 18080 18081 18180 18181 "${mailpit_smtp##*:}" "${mailpit_api##*:}" "${syslog_addr##*:}" "${webhook_addr##*:}"; do
  if (exec 3<> "/dev/tcp/127.0.0.1/$port") 2> /dev/null; then
    echo "127.0.0.1:$port is in use; the bundle test needs it" >&2
    exit 1
  fi
done
docker rm -f -v "$host" "$mailpit" > /dev/null 2>&1 || true
# The story uses two of the server's addresses, and EASYRMM_LISTEN_HTTPS takes
# one. When the wildcard cannot be bound, the server (with its remote-access
# listener, which follows it) is on 127.0.0.1, and connections to the second
# address are sent there.
if [ "$https_listen" != :443 ]; then
  command -v iptables > /dev/null || as_root sh -c 'command -v iptables' > /dev/null ||
    { echo "iptables is required while another program holds port 443" >&2; exit 1; }
  rule=(-p tcp -d "${second#https://}" -m multiport --dports "443,4443" -j DNAT --to-destination 127.0.0.1)
  as_root iptables -t nat -I OUTPUT "${rule[@]}"
  forward=("${rule[@]}")
  echo "The server listens on $https_listen; ${second#https://} is forwarded to it."
fi

# --- Images -------------------------------------------------------------------
if [ -z "${EASYRMM_BUNDLE_SERVER_IMAGE:-}" ]; then
  echo "Building EasyRMM's server image ..."
  docker build -q -f "$root/docker/server/Dockerfile" --build-arg VERSION=v0.0.0-bundle -t "$server_image" "$root" > /dev/null
fi
if [ -z "${EASYRMM_BUNDLE_ENGINE_IMAGE:-}" ]; then
  echo "Building EasyPatch's Linux agent packages, signed with a key made for this run ..."
  "$root/easypatch/scripts/build-test-agent-packages.sh" --arch x64 > "$work/packages.log" 2>&1 ||
    { tail -n 40 "$work/packages.log" >&2; exit 1; }
  echo "Building EasyPatch's server image with them ..."
  docker build -q -f "$root/easypatch/deployment/server/Dockerfile" -t "$engine_image" "$root/easypatch" > /dev/null
  "$root/easypatch/scripts/check-image-agent-packages.sh" "$engine_image" > /dev/null
fi
# The packet viewer (ADR-0110) runs from the compose file too: its image has the server's tag, so ${EASYRMM_PCAPVIEW_IMAGE}:${EASYRMM_VERSION} finds it.
pcapview_repo=$project/easyrmm-pcapview
echo "Building the packet viewer's image ..."
docker build -q -f "$root/docker/pcapview/Dockerfile" -t "$pcapview_repo:${server_image##*:}" "$root/docker/pcapview" > /dev/null
echo "Building the Linux machine ..."
docker build -q -t "$host_image" "$root/scripts/e2e/bundle-host" > /dev/null

# --- The deployment -----------------------------------------------------------
"$root/scripts/release/deploy-tree.sh" "$work/easyrmm"
(cd "$deploy" && as_root ./scripts/setup.sh --hostname 127.0.0.1 --ip-addresses "127.0.0.1,${second#https://}" \
  --data-root "$work/data" > /dev/null)
# setup.sh --upgrade, as a release's bundle runs it: every setting from .env
# (here the data root, which is not the default), and the server version the
# bundle's .env.example names.
srv_before=$(test -e /srv/easyrmm && echo yes || echo no)
# The deployment stands for one that runs the release deploy/upgrade-from
# names: setup.sh --upgrade refuses a jump over that stop, and a deployment
# whose version it cannot learn.
as_root sed -i "s/^EASYRMM_VERSION=.*/EASYRMM_VERSION=$(cat "$deploy/upgrade-from")/" "$deploy/.env"
as_root sed -i 's/^EASYRMM_VERSION=.*/EASYRMM_VERSION=9.9.9/' "$deploy/.env.example"
as_root rm -rf "$work/data/meshcentral/backups" "$work/data/updater"
(cd "$deploy" && as_root ./scripts/setup.sh --upgrade > /dev/null < /dev/null)
as_root grep -qx 'EASYRMM_VERSION=9.9.9' "$deploy/.env" ||
  { echo "setup.sh --upgrade did not set the bundle's server version" >&2; exit 1; }
[ "$(as_root stat -c '%u %a' "$work/data/meshcentral/backups")" = "65532 700" ] ||
  { echo "setup.sh --upgrade did not make the data directories under .env's data root" >&2; exit 1; }
[ "$srv_before" = yes ] || ! test -e /srv/easyrmm ||
  { echo "setup.sh --upgrade made directories under the default data root" >&2; exit 1; }
# --- The ballast (ADR-0060) -----------------------------------------------------
# setup.sh keeps the log store's ballast in the logs root: 2 GiB of random data
# when there is room above the floor. Where there is, it is that size, readable by
# root only and not compressible; deleted, the next run writes it again; where
# there is not, the run warns and goes on, and an upgrade is never failed over it.
logs_root=$work/data-logs
ballast_ok() {
  [ "$(as_root stat -c '%s %a' "$logs_root/ballast")" = "2147483648 600" ] ||
    { echo "the ballast is not 2 GiB with mode 600" >&2; exit 1; }
  # Random data does not shrink: the first MiB compresses to about itself.
  gz=$(as_root head -c 1048576 "$logs_root/ballast" | gzip -c | wc -c)
  [ "$gz" -gt 1040000 ] || { echo "the ballast compresses ($gz bytes for 1 MiB): it is not random" >&2; exit 1; }
}
as_root rm -f "$logs_root/ballast"
ballast_log=$work/ballast.log
(cd "$deploy" && as_root ./scripts/setup.sh --upgrade > "$ballast_log" 2>&1 < /dev/null) ||
  { cat "$ballast_log" >&2; echo "setup.sh --upgrade failed over the ballast" >&2; exit 1; }
if as_root test -s "$logs_root/ballast"; then
  grep -q 'Ballast file written' "$ballast_log" || { echo "a ballast appeared without being written" >&2; exit 1; }
  ballast_ok
  echo "The ballast: written again after it was deleted, 2 GiB of random data."
else
  grep -qi 'warning:.*ballast' "$ballast_log" || { echo "no ballast and no warning about it" >&2; cat "$ballast_log" >&2; exit 1; }
  if as_root test -e "$logs_root/ballast.tmp"; then echo "a half-written ballast was left" >&2; exit 1; fi
  echo "The ballast: this runner has too little room for it; the run warned and went on."
fi

as_root sed -i \
  -e "s|^EASYRMM_IMAGE=.*|EASYRMM_IMAGE=${server_image%:*}|" -e "s|^EASYRMM_VERSION=.*|EASYRMM_VERSION=${server_image##*:}|" \
  -e "s|^EASYPATCH_IMAGE=.*|EASYPATCH_IMAGE=${engine_image%:*}|" -e "s|^EASYPATCH_VERSION=.*|EASYPATCH_VERSION=${engine_image##*:}|" \
  -e "s|^EASYRMM_LISTEN_HTTPS=.*|EASYRMM_LISTEN_HTTPS=$https_listen|" \
  "$deploy/.env"
echo "EASYRMM_PCAPVIEW_IMAGE=$pcapview_repo" | as_root tee -a "$deploy/.env" > /dev/null

ss -ltnH | awk '{print $4}' | sort -u > "$work/listening.before"
echo "Starting the deployment (docker compose, project $project) ..."
up=true
compose up -d --no-build --quiet-pull
for _ in $(seq 1 150); do
  if curl -fsS http://127.0.0.1:18081/readyz > /dev/null 2>&1 &&
    curl -fsS http://127.0.0.1:18180/health/ready > /dev/null 2>&1 &&
    curl -fsSk "$public/api/v1/auth/session" -o /dev/null -w '%{http_code}' 2> /dev/null | grep -q '^[24]'; then
    break
  fi
  sleep 2
done
curl -fsS http://127.0.0.1:18081/readyz > /dev/null || { echo "EasyRMM did not become ready" >&2; exit 1; }
curl -fsS http://127.0.0.1:18180/health/ready > /dev/null || { echo "the patching engine did not become ready" >&2; exit 1; }
# The log store (ADR-0060) is on in a fresh install, with no host step: setup.sh made its passwords,
# Compose started it, and it answers. (The console's /api/v1/logs pages answer 200 in the Playwright run.)
[ "$(compose ps --status running --services | grep -cx logs-postgres)" = 1 ] ||
  { echo "the log store (logs-postgres) is not running" >&2; exit 1; }
for _ in $(seq 1 30); do
  as_root docker exec "$project-logs-postgres-1" pg_isready -h 127.0.0.1 -p 15433 -U postgres > /dev/null 2>&1 && break
  sleep 1
done
as_root docker exec "$project-logs-postgres-1" pg_isready -h 127.0.0.1 -p 15433 -U postgres > /dev/null ||
  { echo "the log store does not accept connections" >&2; exit 1; }

# --- Only the edge beyond loopback ---------------------------------------------
sleep 5
ss -ltnH | awk '{print $4}' | sort -u > "$work/listening.after"
outside=$(comm -13 "$work/listening.before" "$work/listening.after" | grep -Ev '^(127\.[0-9.]+|\[::1\]|\[::ffff:127\.[0-9.]+\]):[0-9]+$' |
  grep -Ev ':(80|443|4443)$' || true)
if [ -n "$outside" ]; then
  printf "Listening beyond loopback, other than the edge:\n%s\n" "$outside" >&2
  exit 1
fi
echo "Beyond loopback, only the edge listens: $(comm -13 "$work/listening.before" "$work/listening.after" |
  grep -Ev '^(127\.[0-9.]+|\[::1\]):' | tr '\n' ' ')"

# The server's certificate, by its public key, for the browser and the gateway test.
spki=$(openssl s_client -connect 127.0.0.1:443 < /dev/null 2> /dev/null | openssl x509 -pubkey -noout |
  openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64)
[ -n "$spki" ] || { echo "could not read the server's certificate" >&2; exit 1; }

# --- The Linux machine ----------------------------------------------------------
docker run -d --name "$host" --hostname "$hostname" --network host --privileged --cgroupns=private \
  --tmpfs /run --tmpfs /run/lock "$host_image" > /dev/null
for _ in $(seq 1 60); do
  state=$(docker exec "$host" systemctl is-system-running 2> /dev/null || true)
  case $state in running | degraded) break ;; esac
  sleep 1
done
case $state in running | degraded) ;; *)
  echo "systemd did not start on the machine ($state)" >&2
  exit 1
  ;;
esac

# --- Mailpit ----------------------------------------------------------------------
# A real SMTP server on loopback, which the server and the engine reach on the
# host's network, as a relay on the same machine. It takes mail without
# signing in.
docker run -d --name "$mailpit" --network host --read-only --tmpfs /tmp:size=64m --cap-drop ALL \
  --security-opt no-new-privileges -e MP_UI_BIND_ADDR="$mailpit_api" "$mailpit_image" \
  --smtp "$mailpit_smtp" --smtp-disable-rdns --disable-version-check > /dev/null
for _ in $(seq 1 60); do
  curl -fsS -o /dev/null "http://$mailpit_api/api/v1/messages?limit=1" 2> /dev/null && break
  sleep 1
done
curl -fsS -o /dev/null "http://$mailpit_api/api/v1/messages?limit=1" || { echo "Mailpit did not start" >&2; exit 1; }

# --- Receivers for forwarded logs ------------------------------------------------
# A syslog receiver over TLS on loopback, one in a network namespace of its own
# joined by a veth pair (what an organization's destination reaches), and a
# webhook receiver. Each is shown to record what is sent to it, so that a test that
# relies on one fails on the receiver, not on the server.
echo "Starting the log receivers ..."
(cd "$root" && go build -o "$work/logreceiver" ./scripts/e2e/logreceiver)
openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes -days 1 -subj "/CN=logreceiver" \
  -addext "subjectAltName=IP:127.0.0.1,IP:10.99.0.2" -keyout "$work/receiver.key" -out "$work/receiver.pem" 2> /dev/null
syslog_out=$work/syslog.log
syslog_ns_out=$work/syslog-ns.log
webhook_out=$work/webhook.log
# Made here, so that this user reads what the receiver in the namespace (root) appends.
: > "$syslog_ns_out"
"$work/logreceiver" syslog --listen "$syslog_addr" --cert "$work/receiver.pem" --key "$work/receiver.key" --out "$syslog_out" &
receivers+=($!)
"$work/logreceiver" webhook --listen "$webhook_addr" --out "$webhook_out" &
receivers+=($!)
as_root ip netns add "$netns"
as_root ip link add "$veth_host" type veth peer name e2eb-n netns "$netns"
as_root ip addr add 10.99.0.1/24 dev "$veth_host"
as_root ip link set "$veth_host" up
as_root ip -n "$netns" addr add 10.99.0.2/24 dev e2eb-n
as_root ip -n "$netns" link set e2eb-n up
as_root ip -n "$netns" link set lo up
as_root ip netns exec "$netns" "$work/logreceiver" syslog --listen "$syslog_ns_addr" --cert "$work/receiver.pem" \
  --key "$work/receiver.key" --out "$syslog_ns_out" &
receivers+=($!)
for addr in "$syslog_addr" "$syslog_ns_addr" "$webhook_addr"; do
  for _ in $(seq 1 30); do
    (exec 3<> "/dev/tcp/${addr%:*}/${addr##*:}") 2> /dev/null && break
    sleep 0.5
  done
done
# frame MESSAGE: one octet-counted syslog frame.
frame() { printf '%d %s' "${#1}" "$1"; }
# probe ADDRESS FILE: sends one frame over TLS and waits for the receiver to record it.
probe() {
  { frame '<38>1 2026-12-04T10:00:00Z bundle-linux-01 sshd 1 - - Failed password for invalid user probe'; sleep 1; } |
    timeout 10 openssl s_client -quiet -connect "$1" > /dev/null 2>&1 || true
  grep -q 'Failed password for invalid user probe' "$2" || { echo "the receiver at $1 recorded nothing" >&2; exit 1; }
}
probe "$syslog_addr" "$syslog_out"
probe "$syslog_ns_addr" "$syslog_ns_out"
# A burst of 200 webhooks, 20 at a time: every one is answered 200 and recorded.
seq 1 200 | xargs -P 20 -I{} curl -fsS -o /dev/null -X POST -d '{"n":{}}' "http://$webhook_addr/hook" ||
  { echo "the webhook receiver refused part of a burst" >&2; exit 1; }
[ "$(wc -l < "$webhook_out")" -eq 200 ] || { echo "the webhook receiver recorded $(wc -l < "$webhook_out") of 200" >&2; exit 1; }
echo "The receivers: syslog on loopback and in a namespace, and a webhook burst of 200, each recorded."

# --- The story ------------------------------------------------------------------
setup_token=$(as_root cat "$work/data/server/setup-token")
echo "Running the story in a browser ..."
(cd "$root/web" && EASYRMM_BUNDLE_URL=$public EASYRMM_BUNDLE_SECOND_URL=$second EASYRMM_BUNDLE_SPKI=$spki \
  EASYRMM_BUNDLE_SETUP_TOKEN=$setup_token EASYRMM_BUNDLE_HOST=$host EASYRMM_BUNDLE_HOSTNAME=$hostname \
  EASYRMM_BUNDLE_SMTP=$mailpit_smtp EASYRMM_BUNDLE_MAILPIT=http://$mailpit_api \
  EASYRMM_BUNDLE_SYSLOG=$syslog_addr EASYRMM_BUNDLE_SYSLOG_OUT=$syslog_out EASYRMM_BUNDLE_SYSLOG_NS=$syslog_ns_addr \
  EASYRMM_BUNDLE_SYSLOG_NS_OUT=$syslog_ns_out EASYRMM_BUNDLE_SYSLOG_CERT=$work/receiver.pem \
  EASYRMM_BUNDLE_WEBHOOK=http://$webhook_addr/hook EASYRMM_BUNDLE_WEBHOOK_OUT=$webhook_out \
  npx playwright test -c playwright.bundle.config.ts)

# --- The gateway ----------------------------------------------------------------
echo "Checking the engine's refusals ..."
key=$(as_root sed -n 's/^EASYRMM_PATCHING_KEY=//p' "$deploy/.env")
(cd "$root" && EASYRMM_BUNDLE_ENGINE_URL=http://127.0.0.1:18180 EASYRMM_BUNDLE_ENGINE_KEY=$key EASYRMM_BUNDLE_URL=$public \
  EASYRMM_BUNDLE_SPKI=$spki go test -tags bundle -count=1 -run TestBundleGateway ./server/internal/easypatch/)

# --- The updater's hold -----------------------------------------------------------
echo "Checking the updater's hold ..."
status=$work/data/updater/status
[ "$(as_root stat -c '%U %a' "$status")" = "root 755" ] ||
  { echo "setup.sh --upgrade did not make $status root's, mode 755" >&2; exit 1; }
# The deployment's tree holds the updater's units, the requests and watchdog pairs too: setup.sh
# installs them from deploy/updater, and the console's Upgrade and Roll back reach
# a host only through that pair. (This host has no updater binary, so setup.sh
# installs no unit here; what a release ships is what is checked.)
for unit in easyrmm-updater.service easyrmm-updater.timer easyrmm-updater-requests.service easyrmm-updater-requests.path easyrmm-watchdog.service easyrmm-watchdog.timer; do
  [ -f "$deploy/updater/$unit" ] ||
    { echo "the deployment's tree has no updater/$unit" >&2; exit 1; }
done
for service in server easypatch-worker; do
  mount=$(as_root docker inspect -f '{{range .Mounts}}{{if eq .Destination "/run/easyrmm-updater"}}{{.Source}} {{.RW}}{{end}}{{end}}' \
    "$(compose ps -q "$service")")
  [ "$mount" = "$status false" ] ||
    { echo "$service mounts the updater's status as '$mount', want '$status false'" >&2; exit 1; }
done
# answer URL: the status code, and whether Retry-After came with it.
answer() {
  rm -f "$work/headers"
  curl -sk -o /dev/null -D "$work/headers" -w '%{http_code}' "$1" || true
  if grep -qi '^retry-after:' "$work/headers" 2> /dev/null; then printf ' retry-after'; fi
}
as_root touch "$status/hold"
compose up -d --no-deps --force-recreate --wait --wait-timeout 300 server > /dev/null
# The server, as its own user, sees the file through its mount, and so does
# the engine's worker.
[ "$(as_root docker top "$(compose ps -q server)" -eo pid,uid | awk 'NR > 1 { print $2 }' | sort -u | paste -sd ' ' -)" = 65532 ] ||
  { echo "the server does not run as 65532" >&2; exit 1; }
[ "$(curl -fsS http://127.0.0.1:18081/readyz)" = "ready, held by the updater" ] ||
  { echo "the server started held does not say so" >&2; exit 1; }
[ "$(compose exec -T easypatch-worker sh -c 'id -u && ls /run/easyrmm-updater' | paste -sd ' ' -)" = "1654 hold" ] ||
  { echo "the engine's worker, as 1654, does not see the hold file through its mount" >&2; exit 1; }
for url in "$public/api/v1/health" "$public/" "https://127.0.0.1:4443/" "http://127.0.0.1/"; do
  got=$(answer "$url")
  [ "$got" = "503 retry-after" ] || { echo "$url while held: $got, want 503 with Retry-After" >&2; exit 1; }
done
as_root rm "$status/hold"
for _ in $(seq 1 20); do
  [ "$(answer "$public/api/v1/health")" = 200 ] && break
  sleep 1
done
[ "$(answer "$public/api/v1/health")" = 200 ] || { echo "the server still answers 503 after the hold" >&2; exit 1; }
echo "The hold: held from its start and healthy, every listener 503 with Retry-After, then served again."
echo "The bundle test passed."
