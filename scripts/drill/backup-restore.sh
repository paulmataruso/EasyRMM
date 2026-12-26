#!/usr/bin/env bash
# Backup and restore drill: follows docs/operations/backup-restore.md on a
# disposable deployment and checks that the restored server is the same
# server to its users and agents.
#
#   sudo scripts/drill/backup-restore.sh [--authentik] [--in-place | --test-restore] WORKDIR
#
# 1. A source host: this checkout, deploy/scripts/setup.sh and the Compose
#    stack, on DRILL_ADDR (127.0.0.2 by default) so it does not collide with
#    anything on the host's own addresses. With --authentik, set up with
#    setup.sh --with-authentik, Authentik at auth.drill.invalid on the same
#    edge.
# 2. Real state: first-run setup, an administrator with an authenticator, a
#    site, a deployment token, and a real agent in a container that enrolls
#    and runs a job. With --authentik, the administrator is made in
#    Authentik instead, from setup.sh's invitation, with a password and an
#    authenticator app, and signs in to EasyRMM through it.
#    Audit forwarding is on, over TCP, to a real syslog receiver (rsyslog,
#    in a container with host networking on the drill's address, set up as
#    in the forwarding guide's example), which writes each record's JSON to
#    a file.
# 3. The backup, with the guide's commands. The changes made after it are
#    forwarded before the host is lost.
# 4. The host is lost: the stack, its data root and its checkout go.
# 5. A new host: a fresh checkout, then the guide's restore steps.
#    With --in-place, 4 and 5 are instead the guide's "Restore in place",
#    over the running deployment and in its checkout: stop it, set its data
#    root and .env aside, then the same restore steps.
# 6. Checks against the restored server:
#    - TLS against the authority saved before the backup;
#    - sign-in with the same password and authenticator, with --authentik
#      through Authentik, as the same Authentik user and the same EasyRMM
#      account;
#    - with --authentik, the same key signing EasyRMM's ID tokens, read
#      from Authentik and from the keys it publishes, and akadmin's password
#      file still opening akadmin;
#    - the audit chain, and what the receiver holds across the restore
#      (ADR-0062): no id with two entry hashes; one audit_log.restored
#      (detected by the new cluster) that resumes after the record before
#      it in the restored log and carries the backup's forwarding position;
#      every record the receiver holds in its range was received before
#      the restore and is not in the restored log; the copies match the
#      originals; Verify integrity lists the restore; and the first new ID
#      is above every ID the lost host wrote;
#    - the same agent, never re-enrolled, reconnecting and running a new
#      job signed by the restored key;
#    - MeshCentral's identity;
#    - the patching engine's organization, read from the engine, and its
#      data-protection keys.
# 7. With --in-place: the set-aside data root and .env are as they were
#    when the deployment stopped, entry by entry and file by file. Then the
#    guide's way back: the restored deployment set aside, the set-aside one
#    put back and started, and the checks of 6 again, with the changes made
#    after the backup back. In place, the guide's steps also save the head
#    with `audit head` and record the restore with `audit restored
#    --discarded`, before each start; the way back records the restored
#    deployment's head the same way, as `operator`.
# 8. With --test-restore (a plain run): the guide's test of a backup. Audit
#    forwarding is stopped with `audit stop-forwarding` before the restored
#    server starts, and the receiver gets nothing after it.
#    after the backup back.
# 9. With --new-name (ADR-0061, "A restore by hand"): the backup is taken
#    before a name is added. Afterwards a name is added through a certificate
#    authority inside the drill (Pebble, as scripts/proof/new-name/ does),
#    the move's step 1 is taken and the agent follows it. The host is lost
#    and the backup restored by hand onto the same version, which knows
#    nothing of the name: the agent can no longer reach its server at the
#    name, and after the agent's real hour of failed requests falls back to
#    its previous address and reports it. The drill waits for that (about
#    70 minutes), then runs the same checks as 6. Pebble's containers and
#    the move's names are removed with the rest.
#
# Needs root (setup.sh sets the data directories' owners), Docker Compose,
# curl, jq, openssl, and network access for the device container's
# packages. See lib.sh for the ports it uses.
set -Eeuo pipefail
# shellcheck source=scripts/drill/lib.sh
source "$(dirname "$0")/lib.sh"

authentik=false
in_place=false
test_restore=false
new_name=false
while [[ ${1:-} == --* ]]; do
  case $1 in
    --authentik) authentik=true ;;
    --in-place) in_place=true ;;
    --test-restore) test_restore=true ;;
    --new-name) new_name=true ;;
    *)
      echo "unknown option $1" >&2
      exit 2
      ;;
  esac
  shift
done
[[ $in_place == false || $test_restore == false ]] || { echo "--in-place and --test-restore do not go together: a test of a backup takes nothing over" >&2; exit 2; }
[[ $new_name == false || $authentik == false ]] || { echo "--new-name and --authentik are separate drills" >&2; exit 2; }
drill_workdir "${1:?usage: backup-restore.sh [--authentik] [--in-place | --test-restore] [--new-name] WORKDIR}"
[[ $authentik == false ]] || setup_args=(--with-authentik --authentik-hostname "$signin_host" --admin-email "$admin_email")
device_image=${DRILL_DEVICE_IMAGE:-debian:13}
device="$COMPOSE_PROJECT_NAME-device"
backups="$work/backups"
# .env holds the key that seals the database's secrets, so it is backed up apart
# from the dumps (the guide's /var/backups/easyrmm-keys).
keys="$work/backup-keys"
mkdir -p "$keys"
mkdir -p "$backups"
chmod 700 "$backups"
cleanup_device() { docker rm -f "$device" >/dev/null 2>&1 || true; }

# The syslog receiver: rsyslog in a container with host networking, listening
# on the drill's address, writing each EasyRMM record's JSON to a line of
# $work/syslog/audit.jsonl (the forwarding guide's example, over TCP).
syslog="$COMPOSE_PROJECT_NAME-syslog"
syslog_port=${DRILL_SYSLOG_PORT:-15514}
received_file="$work/syslog/audit.jsonl"
cleanup_syslog() { docker rm -f "$syslog" >/dev/null 2>&1 || true; }
start_syslog() {
  mkdir -p "$work/syslog"
  cat >"$work/syslog/rsyslog.conf" <<CONF
global(maxMessageSize="64k" workDirectory="/var/log/drill")
module(load="imtcp")
input(type="imtcp" address="$addr" port="$syslog_port" ruleset="easyrmm")
template(name="easyrmm-json" type="string" string="%msg%\n")
ruleset(name="easyrmm") {
  if \$app-name == "easyrmm" then {
    action(type="omfile" file="/var/log/drill/audit.jsonl" template="easyrmm-json")
  }
}
CONF
  cleanup_syslog
  docker run -d --name "$syslog" --network host -v "$work/syslog:/var/log/drill" "$device_image" sh -c '
set -e
apt-get update -qq && apt-get install -y -qq rsyslog >/dev/null
exec rsyslogd -n -f /var/log/drill/rsyslog.conf' >/dev/null
  local _
  for _ in $(seq 1 90); do
    if (exec 3<>"/dev/tcp/$addr/$syslog_port") 2>/dev/null; then return 0; fi
    sleep 2
  done
  fail "the syslog receiver did not start (docker logs $syslog)"
}
# received: every record the receiver holds, one JSON object per line.
received() { jq -c . "$received_file"; }
# fwd: the destination that carries the audit log (ADR-0060 made forwarding a list).
fwd() { call 200 GET /api/v1/syslog-destinations | jq -c '[.items[] | select(.carriesAudit)][0]'; }
# wait_forwarded: audit forwarding is on and has nothing left to send.
wait_forwarded() {
  local s="" _
  for _ in $(seq 1 60); do
    s=$(fwd)
    if [[ $(jq -r '.status.backlog' <<<"$s") == 0 && $(jq -r '.enabled' <<<"$s") == true ]]; then return 0; fi
    sleep 2
  done
  fail "audit forwarding did not catch up: $s"
}
# newest_audit [BEFORE]: the ID of the newest audit record (before BEFORE).
newest_audit() { call 200 GET "/api/v1/audit?limit=1${1:+&before=$1}" | jq -r '.items[0].id'; }
# audit_head: `audit head` of the stopped deployment: <id>:<hash>.
audit_head() { compose run --rm --no-deps -T server audit head 2>>"$work/compose.log"; }
# wait_postgres: the deployment's PostgreSQL is healthy.
wait_postgres() {
  local _
  for _ in $(seq 1 60); do
    [[ $(docker inspect -f '{{.State.Health.Status}}' "$(compose ps -q postgres)") == healthy ]] && return 0
    sleep 2
  done
  fail "PostgreSQL did not become healthy"
}
# ------------------------------------------------------------------ --new-name
# A certificate authority inside the drill (Pebble, with its mock DNS, on host
# networking and ports of its own), and the pieces to add a name through it
# and take the move's step 1 (ADR-0061). The server gets the authority's
# directory in .env and the names in its /etc/hosts; the agent too.
nn_console=rmm.drill.test
nn_mesh=mesh.rmm.drill.test
nn_dir="$work/pebble"
nn_acme=19410
nn_mgmt=19411
nn_dns=19412
nn_chall=19413
nn_pebble="$COMPOSE_PROJECT_NAME-pebble"
nn_dnsname="$COMPOSE_PROJECT_NAME-challtest"
wait_rounds=100
device_args=()
if [[ $new_name == true ]]; then
  [[ $in_place == false ]] || { echo "--new-name does not combine with --in-place" >&2; exit 2; }
  device_args=(--add-host "$nn_console:$addr" --add-host "$nn_mesh:$addr" -e SSL_CERT_FILE=/pebble/root.pem -v "$nn_dir:/pebble:ro")
  # The agent's real hour of failed requests, then its check at the previous
  # address: about 70 minutes, with room for a loaded machine.
  wait_rounds=2000
fi

pebble_down() { docker rm -f "$nn_pebble" "$nn_dnsname" >/dev/null 2>&1 || true; }

pebble_up() {
  local p id _
  for p in $nn_acme $nn_mgmt $nn_dns $nn_chall; do
    ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null || fail "127.0.0.1:$p is in use; the --new-name drill needs it for Pebble"
  done
  mkdir -p "$nn_dir"
  cat >"$nn_dir/config.json" <<EOF
{"pebble":{"listenAddress":"127.0.0.1:$nn_acme","managementListenAddress":"127.0.0.1:$nn_mgmt",
"certificate":"test/certs/localhost/cert.pem","privateKey":"test/certs/localhost/key.pem",
"httpPort":80,"tlsPort":443,"ocspResponderURL":"","externalAccountBindingRequired":false,
"domainBlocklist":["blocked-domain.example"],"retryAfter":{"authz":1,"order":1},
"profiles":{"default":{"description":"drill","validityPeriod":86400}}}}
EOF
  docker run -d --name "$nn_dnsname" --network host ghcr.io/letsencrypt/pebble-challtestsrv:2.8.0 \
    -http01 "" -https01 "" -tlsalpn01 "" -doh "" -dns01 "127.0.0.1:$nn_dns" -management "127.0.0.1:$nn_chall" \
    -defaultIPv4 "$addr" -defaultIPv6 "" >/dev/null
  docker run -d --name "$nn_pebble" --network host -e PEBBLE_VA_NOSLEEP=1 -e PEBBLE_WFE_NONCEREJECT=0 \
    -v "$nn_dir":/cfg:ro ghcr.io/letsencrypt/pebble:2.8.0 -config /cfg/config.json -dnsserver "127.0.0.1:$nn_dns" >/dev/null
  id=$(docker create ghcr.io/letsencrypt/pebble:2.8.0)
  docker cp "$id:/test/certs/pebble.minica.pem" "$nn_dir/minica.pem"
  docker rm "$id" >/dev/null
  for _ in $(seq 1 30); do
    curl -ksSf -o "$nn_dir/root.pem" "https://127.0.0.1:$nn_mgmt/roots/0" 2>/dev/null && return 0
    sleep 1
  done
  fail "Pebble did not answer (docker logs $nn_pebble)"
}

# name_override DEPLOY: the server reaches Pebble's directory and resolves the
# names, in a Compose override next to the shipped file.
name_override() {
  cat >"$1/docker-compose.override.yml" <<EOF
services:
  server:
    extra_hosts:
      - "$nn_console:$addr"
      - "$nn_mesh:$addr"
    volumes:
      - $nn_dir/minica.pem:/etc/easyrmm/pebble-minica.pem:ro
EOF
  # EASYRMM_IP_ADDRESSES: an added name must point at an address of the
  # server, and 127.0.0.2 is on no interface.
  sed -i -e '/^EASYRMM_ACME_DIRECTORY=/d' -e '/^EASYRMM_ACME_CA_FILE=/d' -e "s|^EASYRMM_IP_ADDRESSES=.*|EASYRMM_IP_ADDRESSES=$addr|" "$1/.env"
  printf 'EASYRMM_ACME_DIRECTORY=https://127.0.0.1:%s/dir\nEASYRMM_ACME_CA_FILE=/etc/easyrmm/pebble-minica.pem\n' "$nn_acme" >>"$1/.env"
}

# napi BASE CACERT JAR METHOD PATH [JSON]: a console API request over a name
# or the address, with its own cookies; prints the body, fails unless 2xx.
napi() {
  local base=$1 ca=$2 jar=$3 method=$4 path=$5 body=${6-} out code
  local args=(-sS --cacert "$ca" --resolve "$nn_console:443:$addr" -b "$jar" -c "$jar" -X "$method" -H "Origin: $base" -w '\n%{http_code}')
  [[ ! -s "$jar.csrf" ]] || args+=(-H "X-CSRF-Token: $(cat "$jar.csrf")")
  [[ -z "$body" ]] || args+=(-H 'Content-Type: application/json' --data-binary "$body")
  out=$(curl "${args[@]}" "$base$path")
  code=${out##*$'\n'}
  out=${out%$'\n'*}
  [[ $code == 2?? ]] || fail "$method $base$path: HTTP $code: $out"
  printf '%s' "$out"
}

# nlogin BASE CACERT JAR: password and authenticator over BASE.
nlogin() {
  local s
  rm -f "$3" "$3.csrf"
  s=$(napi "$1" "$2" "$3" POST /api/v1/auth/login "$(jq -nc --arg e "$admin_email" --arg p "$password" '{email:$e, password:$p}')")
  jq -r .csrfToken <<<"$s" >"$3.csrf"
  s=$(napi "$1" "$2" "$3" POST /api/v1/auth/mfa/verify "$(jq -nc --arg c "$(totp_fresh "$(cat "$state/totp-secret")")" '{code:$c}')")
  jq -r .csrfToken <<<"$s" >"$3.csrf"
}

# nstepup BASE CACERT JAR: step-up authentication for the next sensitive call.
nstepup() {
  napi "$1" "$2" "$3" POST /api/v1/auth/step-up/totp "$(jq -nc --arg c "$(totp_fresh "$(cat "$state/totp-secret")")" '{code:$c}')" >/dev/null
}

# device_origin: the origin the agent last reached the server on, from the
# database.
device_origin() {
  compose exec -T -u postgres postgres psql -p 15432 -At easyrmm \
    -c "select agent_last_origin from devices where agent_uninstalled_at is null limit 1" | tr -d '\r'
}

# new_name_move: adds the name (both certificates from Pebble), has a browser
# confirm it, and takes step 1; waits until the agent reaches the server there.
new_name_move() {
  local ip_jar="$state/ip-jar" name_jar="$state/name-jar" base="https://$nn_console" s _
  # The current time step was used by the sign-in; the next is a fresh one.
  echo $(($(date +%s) / 30)) >"$state/totp-step"
  nlogin "$url" "$state/ca.pem" "$ip_jar"
  nstepup "$url" "$state/ca.pem" "$ip_jar"
  napi "$url" "$state/ca.pem" "$ip_jar" POST /api/v1/settings/certificates/added-name \
    "$(jq -nc --arg c "$nn_console" --arg m "$nn_mesh" '{console:$c, mesh:$m}')" >/dev/null
  for _ in $(seq 1 60); do
    s=$(napi "$url" "$state/ca.pem" "$ip_jar" GET /api/v1/settings/certificates/added-name)
    jq -e '.pair.held | length > 0 and ([.[]] | all)' <<<"$s" >/dev/null && break
    sleep 3
  done
  jq -e '.pair.held | length > 0 and ([.[]] | all)' <<<"$s" >/dev/null || fail "the certificates for $nn_console were not ordered: $s"
  ok "name $nn_console added: both certificates ordered from Pebble"
  # A browser signs in at the name (routing, certificate, origin check) and confirms it.
  # (Until the name is trusted it is served with the server's own authority's
  # certificate, which is what this browser verifies against.)
  nlogin "$base" "$state/ca.pem" "$name_jar"
  napi "$base" "$state/ca.pem" "$name_jar" POST /api/v1/settings/certificates/added-name/browser-confirm '{}' >/dev/null
  for _ in $(seq 1 80); do
    s=$(napi "$url" "$state/ca.pem" "$ip_jar" GET /api/v1/settings/certificates/added-name)
    [[ $(jq -r .pair.state <<<"$s") == trusted ]] && break
    sleep 3
  done
  [[ $(jq -r .pair.state <<<"$s") == trusted ]] || fail "the name did not become trusted: $s"
  # The certificate the agent will check: Pebble's, verified against its root.
  openssl s_client -connect "$addr:443" -servername "$nn_console" -verify_hostname "$nn_console" -CAfile "$nn_dir/root.pem" \
    -verify_return_error </dev/null 2>&1 | grep -q 'Verification: OK' ||
    fail "the certificate served at $nn_console does not verify against Pebble's root"
  ok "signed in at $base and confirmed it; the name is trusted and its certificate verifies against Pebble's root"
  nstepup "$url" "$state/ca.pem" "$ip_jar"
  napi "$url" "$state/ca.pem" "$ip_jar" POST /api/v1/settings/names/move \
    "$(jq -nc --arg c "$base" --arg m "https://$nn_mesh" '{console:$c, mesh:$m}')" >/dev/null
  for _ in $(seq 1 90); do
    [[ $(device_origin) == "$base" ]] && break
    sleep 2
  done
  [[ $(device_origin) == "$base" ]] || fail "the agent did not follow step 1 to $base (docker logs $device)"
  ok "step 1 taken: the agent reaches the server at $base"
}

# wait_authentik: Authentik answers at its name through the edge, and
# authentik-setup, which keeps running, has found Authentik in step with the
# console's names (healthy).
wait_authentik() {
  local s _
  for _ in $(seq 1 300); do
    s=$(docker inspect -f '{{.State.Status}} {{if .State.Health}}{{.State.Health.Status}}{{end}}' "$(compose ps -a -q authentik-setup)" 2>/dev/null || true)
    case $s in
      "running healthy")
        curl -fsS --cacert "$state/ca.pem" --resolve "$signin_host:443:$addr" -o /dev/null "$signin/-/health/ready/" 2>/dev/null &&
          return 0
        ;;
      "exited "* | "restarting "* | *" unhealthy") fail "authentik-setup failed ($s): docker compose logs authentik-setup" ;;
    esac
    sleep 2
  done
  fail "Authentik did not become ready: docker compose logs authentik-worker authentik-setup"
}

# sign_in_again: sign-in as it starts on EasyRMM's sign-in page, in a
# browser with no session at EasyRMM or at Authentik.
sign_in_again() {
  local start
  rm -f "$state/cookies"
  csrf=""
  start=$(call 200 GET /api/v1/auth/sso | jq -r '.providers[] | select(.name == "Authentik") | .startUrl')
  [[ -n "$start" ]] || fail "EasyRMM's sign-in page offers no Authentik: $(call 200 GET /api/v1/auth/sso)"
  [[ $start != /* ]] || start="$url$start"
  sign_in_authentik "$start"
  [[ $stages == "ak-stage-identification ak-stage-password ak-stage-authenticator-validate" ]] ||
    fail "signing in through Authentik went through: $stages"
}

# authentik_facts: what Authentik itself holds, read with its own shell, as
# one JSON line: the key EasyRMM's provider signs ID tokens with (name, key
# id, SHA-256 fingerprint of its certificate); the administrator's user (id,
# uuid, and the subject EasyRMM links the account to) and confirmed
# authenticator apps; whether akadmin's password file opens akadmin; and
# whether the user made after the backup exists.
authentik_facts() {
  compose exec -T -e DRILL_EMAIL="$admin_email" authentik-worker /bin/sh /easyrmm/bin/start.sh shell -c '
import json, os
from authentik.core.models import User
from authentik.providers.oauth2.models import OAuth2Provider
from authentik.stages.authenticator_totp.models import TOTPDevice
key = OAuth2Provider.objects.get(name="EasyRMM").signing_key
user = User.objects.get(username=os.environ["DRILL_EMAIL"])
with open("/easyrmm/secrets/akadmin-password", encoding="utf-8") as f:
    akadmin = User.objects.get(username="akadmin").check_password(f.read().rstrip("\n"))
print("easyrmm-drill: " + json.dumps({
    "key": {"name": key.name, "kid": key.kid, "sha256": key.fingerprint_sha256},
    "user": {"id": user.pk, "uuid": str(user.uuid), "subject": user.uid,
             "authenticators": TOTPDevice.objects.filter(user=user, confirmed=True).count()},
    "akadminPasswordFile": akadmin,
    "afterBackup": User.objects.filter(username="after-backup@drill.invalid").exists(),
}, sort_keys=True))
' 2>>"$work/compose.log" | sed -n 's/^easyrmm-drill: //p'
}

# published_keys: the keys Authentik publishes for EasyRMM's provider, which
# EasyRMM verifies ID tokens with: each one's key id and the SHA-256
# fingerprint of its certificate, computed here.
published_keys() {
  local kid cert
  curl -fsS --cacert "$state/ca.pem" --resolve "$signin_host:443:$addr" "$signin/application/o/easyrmm/jwks/" |
    jq -r '.keys[] | "\(.kid) \(.x5c[0])"' | while read -r kid cert; do
    printf '%s %s\n' "$kid" "$(printf %s "$cert" | base64 -d | openssl dgst -sha256 -r | cut -d' ' -f1)"
  done
}

# tree_manifest DIR: every entry under DIR with its type, owner, mode, size,
# modification time and name, then every file's SHA-256: what setting DIR
# aside must leave as it was.
tree_manifest() {
  (
    cd "$1"
    find . -mindepth 1 -printf '%y %U:%G %m %s %T@ %p\n' | LC_ALL=C sort -k6
    find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum
  )
}

# ---------------------------------------------------------------- source
step "Source host: setup.sh and the Compose stack on $addr"
stack_up "$work/host-a"
ok "certificate authority saved"
if [[ $new_name == true ]]; then
  trap pebble_down EXIT
  pebble_up
  name_override "$work/host-a/deploy"
  compose up -d >>"$work/compose.log" 2>&1
  wait_ready
  ok "Pebble up (directory on 127.0.0.1:$nn_acme); the server reaches it and resolves $nn_console"
fi

if [[ $authentik == true ]]; then
  wait_authentik
  ok "Authentik ready at $signin, through the edge"
  step "Real state: an administrator made in Authentik, an agent, a job"
  invitation=$(grep -o "$signin/if/flow/easyrmm-enrollment/?itoken=[0-9a-f-]*" "$state/setup.out" || true)
  [[ -n "$invitation" ]] || fail "setup.sh printed no invitation"
  sign_in_authentik "$invitation"
  [[ $stages == "ak-stage-prompt ak-stage-authenticator-validate ak-stage-authenticator-totp" ]] ||
    fail "the invitation's sign-up went through: $stages"
  ok "administrator made in Authentik from setup.sh's invitation ($stages), signed in to EasyRMM through it"
  sign_in_again
  ok "signed in again through Authentik with the same email, password and authenticator ($stages)"
  org=$(call 201 POST /api/v1/organizations '{"name":"Drill Org","timezone":"UTC"}' | jq -r .id)
else
  step "Real state: setup, an administrator with an authenticator, an agent, a job"
  first_admin
  ok "administrator signed in with an authenticator"
  org=$(call 200 GET /api/v1/organizations | jq -r '.items[0].id')
fi
site=$(call 201 POST "/api/v1/organizations/$org/sites" '{"name":"Drill site","timezone":"UTC"}' | jq -r .id)
token=$(call 201 POST "/api/v1/sites/$site/enrollment-tokens" '{"name":"Drill","expiresInDays":1}' | jq -r .secret)

# What install.sh does over its pinned connection, minus the systemd unit
# (the container has none). The container lives through the whole drill:
# the same agent, with the same device key, must reach the restored server.
cleanup_device
docker run -d --name "$device" --hostname drill-device --network host "${device_args[@]}" \
  -e EASYRMM_TOKEN="$token" -e PIN="sha256//$pin" -e SERVER="$url" "$device_image" sh -c '
set -e
apt-get update -qq && apt-get install -y -qq curl ca-certificates >/dev/null
case $(uname -m) in x86_64) arch=amd64 ;; aarch64) arch=arm64 ;; *) echo "unsupported $(uname -m)"; exit 1 ;; esac
mkdir -p /opt/easyrmm && cd /opt/easyrmm
get() { curl -fsSL --proto =https --insecure --pinnedpubkey "$PIN" -o "$1" "$SERVER/api/agent/v1/$2"; }
get easyrmm-agent "download/easyrmm-agent-linux-$arch"
get SHA256SUMS download/SHA256SUMS
grep " easyrmm-agent-linux-$arch\$" SHA256SUMS | sed "s/easyrmm-agent-linux-$arch/easyrmm-agent/" | sha256sum -c - >/dev/null
get ca.pem ca.pem
chmod 755 easyrmm-agent
./easyrmm-agent enroll --server "$SERVER" --ca-file /opt/easyrmm/ca.pem
exec ./easyrmm-agent run' >/dev/null

device_json() { call 200 GET /api/v1/devices | jq -c '[.items[] | select(.hostname == "drill-device")][0] // empty'; }
dev=""
for _ in $(seq 1 120); do
  d=$(device_json)
  if [[ -n "$d" && $(jq -r .online <<<"$d") == true ]]; then
    dev=$(jq -r .id <<<"$d")
    break
  fi
  sleep 3
done
[[ -n "$dev" ]] || fail "the agent did not enroll (docker logs $device)"
ok "agent enrolled and online: device $dev"

script=$(call 201 POST /api/v1/scripts "$(jq -nc --arg o "$org" \
  '{organizationId:$o, name:"Drill", shell:"bash", body:"echo \"drill-$1\"", timeoutSeconds:60}')" | jq -r .id)

# run_job ARG: runs the script on the device and checks its output.
run_job() {
  local job j status out
  job=$(call 201 POST /api/v1/jobs "$(jq -nc --arg s "$script" --arg d "$dev" --arg a "$1" '{scriptId:$s, deviceIds:[$d], args:[$a]}')" | jq -r .id)
  for _ in $(seq 1 60); do
    j=$(call 200 GET "/api/v1/jobs/$job")
    [[ $(jq -r .finished <<<"$j") == true ]] && break
    sleep 2
  done
  status=$(jq -r '.runs[0].status' <<<"$j")
  [[ "$status" == succeeded ]] || fail "job $job ended $status: $j"
  # Output has an endpoint of its own, each read audited (ADR-0063).
  out=$(call 200 GET "/api/v1/job-runs/$(jq -r '.runs[0].id' <<<"$j")/output" | jq -r .stdout)
  [[ "$out" == *"drill-$1"* ]] || fail "job $job printed $out"
  ok "job ran on the agent and printed drill-$1"
}
run_job before

# Audit forwarding to the receiver, from the beginning, so that it holds the
# whole log before the backup.
start_syslog
call 201 POST /api/v1/syslog-destinations "$(jq -nc --arg h "$addr" --argjson p "$syslog_port" \
  '{name:"Audit log", carriesAudit:true, enabled:true, transport:"tcp", host:$h, port:$p, facility:13, startFrom:"beginning"}')" >/dev/null
wait_forwarded
ok "audit forwarding on, over TCP to rsyslog at $addr:$syslog_port: $(received | wc -l) records received"

remote_agent=$(device_json | jq -r .remoteAgent)
before_audit=$(call 200 GET /api/v1/audit/verify)
[[ $(jq -r '.firstBadId // empty' <<<"$before_audit") == "" ]] || fail "audit chain broken before the backup: $before_audit"
audit_checked=$(jq -r .checked <<<"$before_audit")
ok "audit chain intact: $audit_checked records"
compgen -G "$data/meshcentral/data/*-cert-public.crt" >/dev/null || fail "no MeshCentral certificates in $data/meshcentral/data"
(cd "$data/meshcentral/data" && sha256sum ./*-cert-public.crt) >"$state/meshcentral-identity"
ok "MeshCentral identity recorded ($(wc -l <"$state/meshcentral-identity") certificates); MeshAgent on the device: $remote_agent"

# engine_org: the patching engine's organization linked to the drill's,
# when the engine also lists it itself.
engine_org() {
  call 200 GET /api/v1/settings/easypatch/organizations | jq -r --arg o "$org" \
    '(.links[] | select(.organizationId == $o) | .easyPatchId) as $id | select([.easyPatch[]?.id] | index($id)) | $id'
}
ep_org=""
for _ in $(seq 1 60); do
  ep_org=$(engine_org)
  [[ -n "$ep_org" ]] && break
  sleep 3
done
[[ -n "$ep_org" ]] || fail "the patching engine has no organization for the drill's: $(call 200 GET /api/v1/settings/easypatch/organizations)"
compgen -G "$data/easypatch/keys/*" >/dev/null || fail "no data-protection keys in $data/easypatch/keys"
(cd "$data/easypatch/keys" && sha256sum ./*) >"$state/engine-keys"
ok "patching engine: organization $ep_org, $(wc -l <"$state/engine-keys") data-protection keys recorded"

if [[ $authentik == true ]]; then
  authentik_facts >"$state/authentik-facts"
  jq -e '.user.authenticators == 1 and .akadminPasswordFile == true and .afterBackup == false' "$state/authentik-facts" >/dev/null ||
    fail "Authentik before the backup: $(cat "$state/authentik-facts")"
  published_keys >"$state/authentik-keys"
  [[ $(wc -l <"$state/authentik-keys") == 1 &&
    $(cut -d' ' -f2 "$state/authentik-keys") == $(jq -r '.key.sha256 | gsub(":"; "") | ascii_downcase' "$state/authentik-facts") ]] ||
    fail "Authentik publishes other keys than its provider's: $(cat "$state/authentik-keys"); $(jq -c .key "$state/authentik-facts")"
  call 200 GET /api/v1/auth/session | jq -r .user.id >"$state/user-id"
  call 200 GET /api/v1/auth/identities | jq -c '[.items[] | {providerName, createdAt}]' >"$state/identities"
  [[ $(jq -r 'map(.providerName) | join(",")' "$state/identities") == Authentik ]] ||
    fail "the administrator's linked identities: $(cat "$state/identities")"
  sha256sum <"$data/authentik/secrets/akadmin-password" >"$state/akadmin-password"
  ok "Authentik: user $(jq -r .user.id "$state/authentik-facts") with $(jq -r .user.authenticators "$state/authentik-facts") authenticator app, linked to EasyRMM account $(cat "$state/user-id") since $(jq -r '.[0].createdAt' "$state/identities")"
  ok "Authentik: EasyRMM's provider signs with \"$(jq -r .key.name "$state/authentik-facts")\", SHA-256 $(jq -r .key.sha256 "$state/authentik-facts"), the one key it publishes; akadmin's password file opens akadmin"
fi

# ---------------------------------------------------------------- backup
step "Backup with the guide's commands"
# The head at the backup, and where forwarding stood: what the restore's record
# must name.
wait_forwarded
backup_head=$(newest_audit)
backup_position=$(fwd | jq -r .status.lastId)
[[ "$backup_position" == "$backup_head" ]] || fail "forwarding stands at $backup_position, the head is $backup_head"
# From docs/operations/backup-restore.md, "Back up", with this drill's
# backup directory and data root.
cd "$work/host-a/deploy"
ts=$(date -u +%Y%m%dT%H%M%SZ)
compose exec -T -u postgres postgres pg_dump -p 15432 \
  --format=custom --exclude-table-data=server_log easyrmm >"$backups/db-$ts.dump" || fail "pg_dump failed"
compose exec -T -u postgres postgres pg_dump -p 15432 \
  --format=custom easypatch >"$backups/easypatch-db-$ts.dump" || fail "pg_dump of the engine's database failed"
tar -C "$work/host-a/deploy" -czf "$keys/env-$ts.tgz" .env
tar -C "$data" -czf "$backups/server-$ts.tgz" server
tar -C "$data" -czf "$backups/easypatch-keys-$ts.tgz" easypatch/keys
if [[ -d "$data/authentik" ]]; then
  compose exec -T -u postgres postgres pg_dump -p 15432 \
    --format=custom authentik >"$backups/authentik-db-$ts.dump" || fail "pg_dump of Authentik's database failed"
  tar -C "$data" -czf "$backups/authentik-$ts.tgz" authentik
fi
compose stop meshcentral >>"$work/compose.log" 2>&1
tar -C "$data" -czf "$backups/meshcentral-$ts.tgz" meshcentral
compose start meshcentral >>"$work/compose.log" 2>&1
ok "backup written: $(find "$backups" -type f -printf '%f (%s bytes) ')"
if [[ $authentik == true ]]; then
  [[ -s "$backups/authentik-db-$ts.dump" && -s "$backups/authentik-$ts.tgz" ]] || fail "the backup has no Authentik"
else
  [[ ! -e "$backups/authentik-db-$ts.dump" && ! -e "$backups/authentik-$ts.tgz" ]] || fail "a backup without Authentik has Authentik's files"
fi

# Changes after the backup: they must not survive the restore. They are
# forwarded before the host is lost, so the receiver holds records the
# restored log does not.
call 201 POST "/api/v1/organizations/$org/sites" '{"name":"After the backup","timezone":"UTC"}' >/dev/null
wait_forwarded
lost_head=$(newest_audit)
[[ $lost_head -gt $backup_head ]] || fail "nothing was written after the backup: head $lost_head, backup head $backup_head"
ok "after the backup the log moved from record $backup_head to $lost_head, and the receiver has them"
if [[ $authentik == true ]]; then
  compose exec -T authentik-worker /bin/sh /easyrmm/bin/start.sh shell -c '
from authentik.core.models import User
User.objects.create(username="after-backup@drill.invalid", email="after-backup@drill.invalid", name="After the backup")
' >>"$work/compose.log" 2>&1 || fail "could not make a user in Authentik"
fi
[[ $new_name == false ]] || new_name_move

# --------------------------------------------------------------- restore
# restore DEPLOY: the guide's restore steps 1 to 5, in the deploy/ directory
# DEPLOY, onto an empty data root and an empty PostgreSQL.
restore() {
  cd "$1"
  # 1. Restore deploy/.env, the server directory, MeshCentral's data, the
  #    engine's keys and, with Authentik, its directory, keeping owners by
  #    number.
  tar -C "$1" -xzf "$keys/env-$ts.tgz"
  mkdir -p "$data"
  tar --numeric-owner -C "$data" -xzf "$backups/server-$ts.tgz"
  tar --numeric-owner -C "$data" -xzf "$backups/meshcentral-$ts.tgz"
  tar --numeric-owner -C "$data" -xzf "$backups/easypatch-keys-$ts.tgz"
  if [[ -f "$backups/authentik-$ts.tgz" ]]; then
    tar --numeric-owner -C "$data" -xzf "$backups/authentik-$ts.tgz"
  fi
  # 2. setup.sh with the same options keeps the restored .env and, with
  #    Authentik, akadmin's password, and issues no invitation.
  out=$(./scripts/setup.sh --hostname "$addr" --data-root "$data" "${setup_args[@]}" </dev/null)
  [[ "$out" == *"leaving it unchanged"* ]] || fail "setup.sh did not keep the restored .env: $out"
  [[ "$out" != *itoken=* ]] || fail "setup.sh issued another invitation on the restored host"
  # 3. PostgreSQL alone; its first start creates the roles and database.
  compose up -d postgres >>"$work/compose.log" 2>&1
  wait_postgres
  # 4. The dump, as the superuser, in one transaction.
  compose exec -T -u postgres postgres pg_restore -p 15432 \
    --dbname=easyrmm --exit-on-error --single-transaction <"$backups/db-$ts.dump" || fail "pg_restore failed"
  compose run --rm easypatch-db-init >>"$work/compose.log" 2>&1 || fail "easypatch-db-init failed"
  compose exec -T -u postgres postgres pg_restore -p 15432 \
    --dbname=easypatch --exit-on-error --single-transaction <"$backups/easypatch-db-$ts.dump" || fail "pg_restore of the engine's database failed"
  if [[ -f "$backups/authentik-db-$ts.dump" ]]; then
    compose run --rm authentik-db-init >>"$work/compose.log" 2>&1 || fail "authentik-db-init failed"
    compose exec -T -u postgres postgres pg_restore -p 15432 \
      --dbname=authentik --exit-on-error --single-transaction <"$backups/authentik-db-$ts.dump" || fail "pg_restore of Authentik's database failed"
  fi
  # 5. The audit log: in place, the restore is recorded with the head saved
  #    before the deployment stopped; a test of a backup stops forwarding.
  if [[ $in_place == true ]]; then
    compose run --rm --no-deps -T server audit restored --discarded "$saved_head" >>"$work/compose.log" 2>&1 ||
      fail "audit restored failed (docker compose logs)"
    ok "restore recorded with audit restored --discarded $saved_head"
  fi
  if [[ $test_restore == true ]]; then
    lines_before_restore=$(received | wc -l)
    compose run --rm --no-deps -T server audit stop-forwarding >>"$work/compose.log" 2>&1 || fail "audit stop-forwarding failed"
    ok "audit forwarding stopped before the restored server starts"
  fi
  # 6. Everything else. (--new-name: the drill's own Pebble override, which
  #    the guide's backup does not hold.)
  [[ $new_name == false ]] || name_override "$1"
  compose up -d >>"$work/compose.log" 2>&1
  wait_ready
  ok "restored server ready"
  if [[ $authentik == true ]]; then
    wait_authentik
    ok "Authentik ready on its restored database"
  fi
}

if [[ $in_place == true ]]; then
  # -------------------------------------------------------------- in place
  step "In place: the guide's steps over the running deployment"
  aside_audit=$(call 200 GET /api/v1/audit/verify | jq -r .checked)
  # From docs/operations/backup-restore.md, "Restore in place".
  # 1. Stop the server, save the audit head (the discarded database's last
  #    record), then stop the deployment, never with -v.
  compose stop server >>"$work/compose.log" 2>&1
  saved_head=$(audit_head)
  [[ $saved_head == "$lost_head":* ]] || fail "audit head printed $saved_head; the newest record is $lost_head"
  ok "server stopped; audit head saved: $saved_head"
  compose down >>"$work/compose.log" 2>&1
  [[ -z $(compose ps -a -q) ]] || fail "docker compose down left containers: $(compose ps -a)"
  [[ -n $(find "$data/postgres" -name PG_VERSION -print -quit) ]] || fail "no PostgreSQL data in $data/postgres"
  tree_manifest "$data" >"$state/set-aside"
  sha256sum <.env >"$state/set-aside-env"
  # 2. The data root, PostgreSQL's data with it, and .env set aside under
  #    one timestamp.
  aside=$(date -u +%Y%m%dT%H%M%SZ)
  mv "$data" "$data.before-restore-$aside"
  mv .env ".env.before-restore-$aside"
  ok "deployment stopped; data root set aside as ${data##*/}.before-restore-$aside ($(grep -c '^[a-z] ' "$state/set-aside") entries, PostgreSQL's data among them), .env as .env.before-restore-$aside"
  # 3. The restore steps, in the same directory.
  restore "$work/host-a/deploy"
else
  # ------------------------------------------------------------------ loss
  step "The host is lost"
  compose down >>"$work/compose.log" 2>&1
  cd "$work"
  rm -rf "$data" "$work/host-a"
  ok "stack removed, data root and checkout deleted; the agent keeps trying"

  step "New host: the guide's restore steps"
  checkout "$work/host-b"
  restore "$work/host-b/deploy"
fi

# --------------------------------------------------------------- checks
# check_forwarding WHEN: what the syslog receiver holds after the restore
# (WHEN=restore) or the way back (WHEN=rollback), after a new change
# (ADR-0062).
check_forwarding() {
  local when=$1 restores=1 detected=cluster restored rid resumes position discarded total lost_all lost_before copies ids have
  if [[ $when == rollback ]]; then
    restores=2
    detected=operator
  fi
  call 201 POST "/api/v1/organizations/$org/sites" "$(jq -nc --arg n "After the $when" '{name:$n, timezone:"UTC"}')" >/dev/null
  if [[ $when == restore && $test_restore == true ]]; then
    # A test of a backup: forwarding was stopped before the start.
    sleep 15
    total=$(received | wc -l)
    [[ $total == "$lines_before_restore" ]] || fail "a test restore sent $((total - lines_before_restore)) records to the receiver"
    [[ $(fwd | jq -r .enabled) == false ]] || fail "forwarding is on after audit stop-forwarding"
    [[ $(call 200 GET /api/v1/audit/verify | jq '.restores | length') -ge 1 ]] || fail "Verify integrity lists no restore"
    ok "the test restore sent nothing to the receiver ($total records, as before the restore); forwarding is off; Verify integrity lists the restore"
    return
  fi
  wait_forwarded
  # No id with two entry hashes: the alarm a collector's rule raises.
  ids=$(received | jq -rs '[group_by(.id)[] | select((map(.entryHash) | unique | length) > 1) | .[0].id] | join(",")')
  [[ -z "$ids" ]] || fail "ids with two entry hashes at the receiver: $ids"
  copies=$(received | jq -s '[group_by(.id)[] | select(length > 1)] | length')
  [[ $(received | jq -s '[.[] | select(.action == "audit_log.restored")] | length') == "$restores" ]] ||
    fail "the receiver holds other than $restores audit_log.restored records"
  restored=$(received | jq -c 'select(.action == "audit_log.restored")' | tail -n 1)
  rid=$(jq -r .id <<<"$restored")
  [[ $(jq -r .details.detectedBy <<<"$restored") == "$detected" ]] || fail "the restore was detected by $(jq -r .details.detectedBy <<<"$restored"), want $detected: $restored"
  resumes=$(jq -r .details.resumesAfter.id <<<"$restored")
  [[ $resumes == "$(newest_audit "$rid")" ]] || fail "the restore resumes after $resumes, not after the record before it in the log"
  [[ $(newest_audit) -gt $rid ]] || fail "the new change's record is not above the restore record $rid"
  # The restore names the head it resumes after, the discarded head when given,
  # and is above every ID the discarded deployment wrote.
  if [[ $when == restore ]]; then
    [[ $resumes == "$backup_head" ]] || fail "the restore resumes after $resumes, not the backup's head $backup_head"
    position=$(jq -r '.details.forwarding[0].restoredPosition' <<<"$restored")
    [[ $position == "$backup_position" ]] || fail "the restore carries forwarding position $position, the backup's was $backup_position"
    [[ $rid -gt $lost_head ]] || fail "the restore record $rid is not above the lost host's head $lost_head"
    if [[ $in_place == true ]]; then
      discarded=$(jq -r '"\(.details.discarded.lastId):\(.details.discarded.entryHash)"' <<<"$restored")
      [[ $discarded == "$saved_head" ]] || fail "the restore names discarded head $discarded, saved with audit head: $saved_head"
    fi
    # Every record the receiver holds in the restore's range was received
    # before the restore, and none is in the restored log.
    read -r lost_all lost_before < <(received | jq -rs --argjson a "$resumes" --argjson r "$rid" '
      to_entries as $e
      | ($e | map(select(.value.id == $r)) | first | .key) as $at
      | [$e[] | select(.value.id > $a and .value.id < $r)] as $in
      | "\($in | length) \($in | map(select(.key < $at)) | length)"')
    [[ $lost_all -ge 1 && $lost_all == "$lost_before" ]] || fail "the receiver's records in the restore's range: $lost_all, $lost_before of them before the restore record"
    ids=$(received | jq -s --argjson a "$resumes" --argjson r "$rid" '[.[] | select(.id > $a and .id < $r) | .id]')
    have=$(call 200 GET "/api/v1/audit?limit=500" | jq '[.items[].id]')
    [[ $(jq -n --argjson l "$ids" --argjson h "$have" '$l - ($l - $h) | length') == 0 ]] || fail "records in the restore's range are in the restored log"
    ok "the receiver holds $lost_all records the restored log does not, all received before the restore record $rid"
  else
    [[ $resumes == "$lost_head" ]] || fail "the way back resumes after $resumes, not after the set-aside head $lost_head"
    discarded=$(jq -r '"\(.details.discarded.lastId):\(.details.discarded.entryHash)"' <<<"$restored")
    [[ $discarded == "$restored_head" ]] || fail "the way back names discarded head $discarded, saved with audit head: $restored_head"
    [[ $rid -gt ${restored_head%%:*} ]] || fail "the way back's record $rid is not above the restored deployment's head ${restored_head%%:*}"
  fi
  [[ $(call 200 GET /api/v1/audit/verify | jq --argjson r "$rid" '.restores | map(.id) | index($r) != null') == true ]] ||
    fail "Verify integrity does not list the restore $rid"
  ok "receiver: one audit_log.restored per restore ($restores), detected by $detected, resuming after record $resumes; no id has two entry hashes ($copies copies, all matching); Verify integrity lists it"
}

# same_server WHEN: the deployment started from the backup (WHEN=restore),
# or the set-aside one put back (WHEN=rollback), is the same server to its
# users and agents. What changed after the backup is gone after the restore
# and back after the rollback.
same_server() {
  local when=$1 back=false audit_min=$audit_checked job=after
  if [[ $when == rollback ]]; then
    back=true
    audit_min=$aside_audit
    job=rollback
  fi
  curl -fsS --cacert "$state/ca.pem" -o /dev/null "$url/" || fail "TLS against the saved authority failed"
  ok "TLS verifies against the authority saved before the backup"

  if [[ $authentik == true ]]; then
    signed_in_at=$(date -u +%s)
    sign_in_again
    [[ $(call 200 GET /api/v1/auth/session | jq -r .user.id) == $(cat "$state/user-id") ]] ||
      fail "signed in to another EasyRMM account than $(cat "$state/user-id")"
    ok "signed in through Authentik with the same email, password and authenticator ($stages), to the same EasyRMM account"
  else
    sign_in
    ok "signed in with the same password and authenticator (the sealed secret opens)"
  fi

  after_audit=$(call 200 GET /api/v1/audit/verify)
  [[ $(jq -r '.firstBadId // empty' <<<"$after_audit") == "" ]] || fail "audit chain broken after the $when: $after_audit"
  [[ $(jq -r .checked <<<"$after_audit") -ge $audit_min ]] || fail "audit records lost: $after_audit, wanted at least $audit_min"
  ok "audit chain intact: $(jq -r .checked <<<"$after_audit") records"
  check_forwarding "$when"

  after_sites=$(call 200 GET "/api/v1/organizations/$org/sites" | jq '[.items[] | select(.name == "After the backup")] | length')
  if [[ $back == true ]]; then
    [[ $after_sites == 1 ]] || fail "the site created after the backup is not back: $after_sites"
    ok "the set-aside data is back: the site created after the backup is there again"
  else
    [[ $after_sites == 0 ]] || fail "a site created after the backup survived"
    ok "the restored data is the backup's: a site created after it is gone"
  fi

  if [[ $authentik == true ]]; then
    ids=$(call 200 GET /api/v1/auth/identities)
    [[ $(jq -c '[.items[] | {providerName, createdAt}]' <<<"$ids") == "$(cat "$state/identities")" ]] ||
      fail "the account's link to Authentik is not the backup's: $ids"
    used=$(jq -r '.items[0].lastUsedAt // empty' <<<"$ids")
    [[ -n "$used" && $(date -u -d "$used" +%s) -ge $signed_in_at ]] || fail "the sign-in did not go through the $when's link: $ids"
    ok "EasyRMM found Authentik's identity in the link made before the backup (linked $(jq -r '.[0].createdAt' "$state/identities"), used $used)"
    facts=$(authentik_facts)
    [[ $(jq -cS 'del(.afterBackup)' <<<"$facts") == "$(jq -cS 'del(.afterBackup)' "$state/authentik-facts")" &&
      $(jq -r .afterBackup <<<"$facts") == "$back" ]] ||
      fail "Authentik is not the one wanted after the $when: before the backup $(cat "$state/authentik-facts"), now $facts"
    if [[ $back == true ]]; then
      ok "Authentik: the same user $(jq -r .user.id <<<"$facts") with the same subject and authenticator app; the user made after the backup is back"
    else
      ok "Authentik: the same user $(jq -r .user.id <<<"$facts") with the same subject and authenticator app; the user made after the backup is gone"
    fi
    published_keys | cmp -s - "$state/authentik-keys" || fail "Authentik publishes other keys: $(published_keys); before: $(cat "$state/authentik-keys")"
    ok "the provider's signing key is unchanged: \"$(jq -r .key.name <<<"$facts")\", SHA-256 $(jq -r .key.sha256 <<<"$facts"), published as key $(cut -c1-16 "$state/authentik-keys")..."
    [[ $(sha256sum <"$data/authentik/secrets/akadmin-password") == "$(cat "$state/akadmin-password")" &&
      $(stat -c '%u:%g %a' "$data/authentik/secrets/akadmin-password") == "1000:1000 600" ]] ||
      fail "akadmin's password file is not the backup's, owned by Authentik: $(stat -c '%u:%g %a' "$data/authentik/secrets/akadmin-password")"
    ok "akadmin's password file is the backup's (Authentik's, mode 600) and still opens akadmin"
  fi

  started_at=$(date -u +%s)
  seen=""
  if [[ $new_name == true ]]; then
    ok "waiting for the agent's real hour of failed requests, then its fall-back to $url (up to $((wait_rounds * 3 / 60)) minutes)"
  fi
  for _ in $(seq 1 "$wait_rounds"); do
    d=$(device_json)
    last=$(jq -r '.lastSeenAt // empty' <<<"$d")
    if [[ -n "$last" && $(date -u -d "$last" +%s) -gt $started_at ]]; then
      seen=$last
      break
    fi
    sleep 3
  done
  [[ -n "$seen" && $(jq -r .id <<<"$d") == "$dev" ]] || fail "the agent did not come back (docker logs $device)"
  ok "the same agent reconnected with its device key: device $dev, last seen $seen"
  if [[ $new_name == true ]]; then
    [[ $(device_origin) == "$url" ]] || fail "the agent reached the restored server on $(device_origin), not on $url"
    [[ $(call 200 GET /api/v1/settings/names | jq -r .primary.console) == "$url" ]] ||
      fail "the restored server's primary name is not $url"
    ok "the agent fell back to $url, the address the restored server knows; the restored server has no move"
  fi
  run_job "$job"

  if [[ "$remote_agent" == true ]]; then
    for _ in $(seq 1 60); do
      [[ $(device_json | jq -r .remoteOnline) == true ]] && break
      sleep 3
    done
    [[ $(device_json | jq -r .remoteOnline) == true ]] || fail "MeshAgent did not reconnect"
    ok "MeshAgent reconnected to MeshCentral"
  fi
  (cd "$data/meshcentral/data" && sha256sum -c --quiet "$state/meshcentral-identity") || fail "MeshCentral's identity changed"
  ok "MeshCentral's identity is unchanged"

  conn=$(call 200 POST /api/v1/settings/easypatch/check)
  [[ $(jq -r .configured <<<"$conn") == true && $(jq -r '.lastError // ""' <<<"$conn") == "" ]] ||
    fail "the patching engine does not answer after the $when: $conn"
  [[ $(engine_org) == "$ep_org" ]] || fail "the engine's organization is not the backup's: $(call 200 GET /api/v1/settings/easypatch/organizations)"
  (cd "$data/easypatch/keys" && sha256sum -c --quiet "$state/engine-keys") || fail "the engine's data-protection keys changed"
  ok "the patching engine has the backup's organization ($ep_org) and keys"
}

step "The restored server is the same server"
same_server restore

if [[ $in_place == true ]]; then
  # -------------------------------------------------------------- rollback
  step "The set-aside deployment is as it stopped"
  tree_manifest "$data.before-restore-$aside" >"$state/set-aside-now"
  cmp -s "$state/set-aside" "$state/set-aside-now" ||
    fail "the set-aside data root changed: diff $state/set-aside $state/set-aside-now"
  [[ $(sha256sum <"$work/host-a/deploy/.env.before-restore-$aside") == "$(cat "$state/set-aside-env")" ]] ||
    fail "the set-aside .env changed"
  ok "the set-aside data root is as it stopped: $(grep -c '^[a-z] ' "$state/set-aside") entries with the same owners, modes, sizes and times, $(grep -vc '^[a-z] ' "$state/set-aside") files with the same contents; .env.before-restore-$aside too"

  step "The guide's way back: the set-aside deployment put back"
  # From "Restore in place", step 4.
  cd "$work/host-a/deploy"
  # The restored deployment's server is stopped and its head read first, then
  # the set-aside deployment's PostgreSQL started alone to record the way back.
  compose stop server >>"$work/compose.log" 2>&1
  restored_head=$(audit_head)
  [[ $restored_head =~ ^[0-9]+:[0-9a-f]{64}$ ]] || fail "audit head of the restored deployment printed $restored_head"
  compose down >>"$work/compose.log" 2>&1
  mv "$data" "$data.failed-restore-$aside"
  mv .env ".env.failed-restore-$aside"
  mv "$data.before-restore-$aside" "$data"
  mv ".env.before-restore-$aside" .env
  compose up -d postgres >>"$work/compose.log" 2>&1
  wait_postgres
  compose run --rm --no-deps -T server audit restored --discarded "$restored_head" >>"$work/compose.log" 2>&1 ||
    fail "audit restored on the way back failed"
  ok "the way back recorded with audit restored --discarded $restored_head"
  compose up -d >>"$work/compose.log" 2>&1
  wait_ready
  ok "the set-aside deployment started again; the restored one set aside as ${data##*/}.failed-restore-$aside"
  if [[ $authentik == true ]]; then
    wait_authentik
    ok "Authentik ready on the set-aside database"
  fi

  step "The deployment put back is the one set aside"
  same_server rollback
fi

# --------------------------------------------------------------- cleanup
step "Clean up"
cleanup_device
cleanup_syslog
compose down >>"$work/compose.log" 2>&1
rm -rf "$data"
[[ $in_place == false ]] || rm -rf "$data.failed-restore-$aside"
ok "drill passed; report in $report"
