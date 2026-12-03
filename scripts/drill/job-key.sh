#!/usr/bin/env bash
# Job key incident drill: follows docs/operations/job-key-incident.md on a
# disposable deployment, with the console's API as the console uses it (every
# step is one the Settings > Job key page offers), and checks that a real
# agent follows each key and keeps running jobs (ADR-0057).
#
#   sudo scripts/drill/job-key.sh WORKDIR
#
# 1. A host: this checkout, deploy/scripts/setup.sh and the Compose stack, an
#    administrator with an authenticator, a site, and a real agent in a
#    container that enrolls and runs a job.
# 2. A planned rotation: the page shows the rotation and the agent reports
#    the new key; finishing it is refused before 24 hours and without the
#    backup's confirmation; a step-up is asked for first.
# 3. The incident: a rotation for a leaked key. Every older key is compromised
#    at once and the planned rotation ends. The agent, never enrolled again,
#    follows the new key by itself and runs a job signed with it.
# 4. The old keys are forgotten: the newest cannot be, and the agent still
#    runs a job.
# 5. The patching engine's credentials: replaced through the console and the
#    host updater (this script runs the updater's `requests` command, which
#    easyrmm-updater-requests.path runs on a host), rolled back, replaced
#    again and finished; the statements key in .env and the engine's key ring
#    change each time, and the stack is healthy and patching answers.
# 6. The certificate authority, end to end: a new authority beside the old, the
#    switch (the server restarts), a stand-in for an EasyPatch agent's
#    settings that follows the new authority by itself, the finish, and the
#    agent taking the old authority out of its trust, then a job.
# 7. The audit chain verifies and holds a record of each change.
#
# Needs root (setup.sh sets the data directories' owners), Docker Compose,
# Go (it builds the updater), curl, jq, openssl, and network access for the
# device container's packages. The updater's Compose project is fixed
# ("easyrmm", docker-compose.yml), so the drill's is too, unless
# DRILL_PROJECT says otherwise (and then step 5 cannot run). See lib.sh for
# the ports it uses.
set -Eeuo pipefail
export DRILL_PROJECT=${DRILL_PROJECT:-easyrmm}
# Agents connect by a DNS name: the certificate authority's replacement teaches
# them the new one with trust instructions, which are for DNS names only.
export DRILL_NAME=${DRILL_NAME:-rmm.drill.test}
# shellcheck source=scripts/drill/lib.sh
source "$(dirname "$0")/lib.sh"

drill_workdir "${1:?usage: job-key.sh WORKDIR}"
# A name would otherwise get a certificate from Let's Encrypt.
setup_args=(--tls-mode internal)
device_image=${DRILL_DEVICE_IMAGE:-debian:13}
device="$COMPOSE_PROJECT_NAME-device"
cleanup_device() { docker rm -f "$device" >/dev/null 2>&1 || true; }

# ---------------------------------------------------------------- source
step "Host: setup.sh and the Compose stack on $addr, as $host_name"
stack_up "$work/host"
ok "certificate authority saved"

step "Real state: setup, an administrator with an authenticator, an agent, a job"
first_admin
ok "administrator signed in with an authenticator"
org=$(call 200 GET /api/v1/organizations | jq -r '.items[0].id')
site=$(call 201 POST "/api/v1/organizations/$org/sites" '{"name":"Drill site","timezone":"UTC"}' | jq -r .id)
token=$(call 201 POST "/api/v1/sites/$site/enrollment-tokens" '{"name":"Drill","expiresInDays":1}' | jq -r .secret)

cleanup_device
docker run -d --name "$device" --hostname drill-device --network host --add-host "$host_name:$addr" \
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

# run_job ARG [SECONDS]: runs the script on the device until a run succeeds
# and prints ARG, for up to SECONDS (default 90). A run signed with a key the
# agent does not trust yet fails; the next one, after it follows, does not.
run_job() {
  local deadline=$((SECONDS + ${2:-90})) job j status out
  while :; do
    job=$(call 201 POST /api/v1/jobs "$(jq -nc --arg s "$script" --arg d "$dev" --arg a "$1" '{scriptId:$s, deviceIds:[$d], args:[$a]}')" | jq -r .id)
    for _ in $(seq 1 60); do
      j=$(call 200 GET "/api/v1/jobs/$job")
      [[ $(jq -r .finished <<<"$j") == true ]] && break
      sleep 2
    done
    status=$(jq -r '.runs[0].status' <<<"$j")
    if [[ "$status" == succeeded ]]; then
      out=$(call 200 GET "/api/v1/job-runs/$(jq -r '.runs[0].id' <<<"$j")/output" | jq -r .stdout)
      [[ "$out" == *"drill-$1"* ]] || fail "job $job printed $out"
      ok "job ran on the agent and printed drill-$1"
      return 0
    fi
    ((SECONDS < deadline)) || fail "no job ran on the agent in ${2:-90} seconds; the last ended $status: $j"
    sleep 10
  done
}
run_job before

# step_up: a second factor for the change that follows, as the console asks
# for it. A code is taken once, so each is for a step not used before.
step_up() {
  call 200 POST /api/v1/auth/step-up/totp "$(jq -nc --arg c "$(totp_fresh "$(cat "$state/totp-secret")")" '{code:$c}')" >/dev/null
}
# The sign-in and the authenticator's setup used the steps up to now.
echo $(($(date +%s) / 30)) >"$state/totp-step"

keys() { call 200 GET /api/v1/settings/job-key; }
# key_field GENERATION FIELD: a key's field on the page.
key_field() { keys | jq -r --argjson g "$1" --arg f "$2" '.keys[] | select(.generation == $g) | .[$f] // empty'; }

# A change without the second factor is refused, and nothing changes.
step "Without a step-up, no change"
call 401 POST /api/v1/settings/job-key/rotate '{"reason":"planned"}' >/dev/null
[[ $(keys | jq '.keys | length') -eq 1 ]] || fail "a rotation started without a step-up: $(keys)"
ok "a rotation without a step-up is refused; one key"
g1=$(keys | jq -r '.keys[0].generation')
fp1=$(key_field "$g1" fingerprint)

# ---------------------------------------------------------------- planned
step "A planned rotation"
step_up
r=$(call 201 POST /api/v1/settings/job-key/rotate '{"reason":"planned"}')
g2=$(jq -r .key.generation <<<"$r")
[[ $(jq -r .markedCompromised <<<"$r") == "[]" || $(jq -r '.markedCompromised | length' <<<"$r") -eq 0 ]] ||
  fail "a planned rotation marked keys compromised: $r"
ok "rotation started: key $g2 follows key $g1"
[[ $(keys | jq -r '.rotation.generation') == "$g2" ]] || fail "the page shows no rotation: $(keys)"
# The agent reports the key it trusts with its next heartbeat.
for _ in $(seq 1 60); do
  [[ $(keys | jq -r '.rotation.devicesReporting') -ge 1 ]] && break
  sleep 5
done
[[ $(keys | jq -r '.rotation.devicesReporting') -ge 1 ]] || fail "the agent never reported the new key: $(keys)"
ok "the agent reports the new key ($(keys | jq -r '"\(.rotation.devicesReporting) of \(.rotation.devicesTotal)"') devices)"
run_job planned

# Finishing needs the backup's confirmation, and 24 hours (the console never
# skips them).
step_up
call 409 POST /api/v1/settings/job-key/finish '{"backupTakenSinceStart":false}' >/dev/null
step_up
call 409 POST /api/v1/settings/job-key/finish '{"backupTakenSinceStart":true}' >/dev/null
[[ $(keys | jq -r '.rotation.generation') == "$g2" ]] || fail "a refused finish ended the rotation: $(keys)"
ok "finishing is refused without the backup's confirmation, and before 24 hours; the rotation goes on"

# ---------------------------------------------------------------- incident
step "The incident: the key leaked"
step_up
r=$(call 201 POST /api/v1/settings/job-key/rotate '{"reason":"compromised"}')
g3=$(jq -r .key.generation <<<"$r")
[[ $(jq -r .endedPlannedRotation <<<"$r") == "$g2" ]] || fail "the planned rotation did not end: $r"
[[ $(jq -r '.markedCompromised | sort | join(",")' <<<"$r") == "$g1,$g2" ]] || fail "wrong keys marked compromised: $r"
ok "rotation for a leak: key $g3 in use; keys $g1 and $g2 marked compromised; the planned rotation ended"
for g in "$g1" "$g2"; do
  [[ -n $(key_field "$g" compromisedAt) ]] || fail "key $g shows no compromise on the page: $(keys)"
done
[[ $(keys | jq -r '.floor') == "$g3" ]] || fail "the new key is not the one in use: $(keys)"
[[ $(keys | jq 'has("rotation")') == false ]] || fail "a rotation still shows: $(keys)"
[[ $(key_field "$g3" fingerprint) != "$fp1" ]] || fail "the new key has the old fingerprint"
ok "the page shows the compromise, the new key in use and no rotation"
# Online devices move in about three minutes: jobs are signed with the new
# key at once, so the first ones fail until the agent trusts it.
run_job incident 600
[[ $(device_json | jq -r .id) == "$dev" ]] || fail "the device is not the one enrolled before"
# A job that ran says only that the agent trusts the key the server signed with:
# right after an incident that is still an older key. Wait until the page shows
# the device on the new key alone, as the guide says before forgetting.
for _ in $(seq 1 120); do
  [[ $(call 200 GET "/api/v1/settings/job-key/devices?state=current" | jq --arg d "$dev" '[.devices[] | select(.id == $d)] | length') -eq 1 ]] && break
  sleep 5
done
[[ $(call 200 GET "/api/v1/settings/job-key/devices?state=current" | jq --arg d "$dev" '[.devices[] | select(.id == $d)] | length') -eq 1 ]] ||
  fail "the device never moved to key $g3: $(call 200 GET /api/v1/settings/job-key/devices | jq -c .)"
ok "the same device, never enrolled again, runs jobs and trusts key $g3 alone"

# ---------------------------------------------------------------- forget
step "Forgetting the compromised keys"
step_up
call 409 POST /api/v1/settings/job-key/forget "$(jq -nc --argjson g "$g3" '{generation:$g}')" >/dev/null
ok "the newest key cannot be forgotten"
for g in "$g1" "$g2"; do
  step_up
  call 200 POST /api/v1/settings/job-key/forget "$(jq -nc --argjson g "$g" '{generation:$g}')" >/dev/null
  [[ -n $(key_field "$g" seedDeletedAt) ]] || fail "key $g shows no deleted seed: $(keys)"
done
ok "keys $g1 and $g2 forgotten: their seeds are deleted and the page says so"
run_job forgotten

# ---------------------------------------------------------------- engine
step "The patching engine's credentials, through the host updater"
command -v go >/dev/null || fail "go is needed to build the updater"
updater="$work/easyrmm-updater"
(cd "$repo" && go build -o "$updater" ./updater/cmd/easyrmm-updater) || fail "the updater did not build"
cat >"$work/updater.conf" <<CONF
deployment = $work/host/deploy
channel = stable
auto_upgrade = no
backup_dir = $work/backups
CONF
chmod 600 "$work/updater.conf"
# What easyrmm-updater-requests.path does when the console leaves a request.
run_updater() { "$updater" --config "$work/updater.conf" requests >>"$work/updater.log" 2>&1 || fail "the updater's requests failed: $(tail -5 "$work/updater.log")"; }
env_file="$work/host/deploy/.env"
env_key() { sed -n 's/^EASYRMM_PATCHING_KEY=//p' "$env_file"; }
ring="$data/easypatch/keys"
engine_path=/api/v1/settings/incident/engine-credentials
# quiet_get PATH: the body, or nothing while the server restarts.
quiet_get() {
  local out code
  out=$(curl -sS --cacert "$state/ca.pem" -b "$state/cookies" -w '\n%{http_code}' "${resolve[@]}" "$url$1" 2>/dev/null) || return 1
  code=${out##*$'\n'}
  [[ "$code" == 200 ]] || return 1
  printf '%s' "${out%$'\n'*}"
}
# wait_engine ID RESULT: until the updater's report is for request ID and ends so.
wait_engine() {
  local e _
  for _ in $(seq 1 100); do
    e=$(quiet_get "$engine_path" || true)
    if [[ -n "$e" && $(jq -r '.last.id // empty' <<<"$e") == "$1" && $(jq -r '.last.result' <<<"$e") == "$2" ]]; then
      printf '%s' "$e"
      return 0
    fi
    sleep 3
  done
  fail "the updater's report never showed $2 for request $1: $(quiet_get "$engine_path" || echo 'no answer')"
}
patching_answers() { call 200 GET /api/v1/patching/package-gaps >/dev/null; }

e=$(call 200 GET "$engine_path")
[[ $(jq -r .available <<<"$e") == true && $(jq -r '.last // empty' <<<"$e") == "" ]] || fail "the card should be available and empty: $e"
ok "the console can ask the host updater (the requests directory is there)"
patching_answers
ok "patching answers through the engine before the replacement"
printf 'ring' >"$ring/drill-marker.txt"
chown 1654:1654 "$ring/drill-marker.txt"
old_key=$(env_key)
[[ -n "$old_key" ]] || fail "no statements key in .env"

# A step-up lasts five minutes and belongs to the session, and the steps above
# left one: sign in again, with a code for a time step not used yet, to have none.
while (($(date +%s) / 30 <= $(cat "$state/totp-step"))); do sleep 2; done
sign_in
echo $(($(date +%s) / 30)) >"$state/totp-step"
call 401 POST "$engine_path/replace" '{"statements":true,"keyRing":true}' >/dev/null
[[ $(find "$data/updater/requests" -type f | wc -l) -eq 0 ]] || fail "a request was filed without a step-up"
ok "a replacement without a step-up is refused and files nothing"
step_up
call 422 POST "$engine_path/replace" '{"statements":false,"keyRing":false}' >/dev/null
ok "a replacement of nothing is refused"

step_up
r=$(call 202 POST "$engine_path/replace" '{"statements":true,"keyRing":true}')
id1=$(jq -r .requestId <<<"$r")
[[ $(find "$data/updater/requests" -type f -name '*.json' | wc -l) -eq 1 ]] || fail "the request is not in the requests directory"
run_updater
wait_ready
e=$(wait_engine "$id1" replaced)
[[ $(jq -r '.last.kept' <<<"$e") == true ]] || fail "the old credentials are not kept: $e"
new_key=$(env_key)
[[ -n "$new_key" && "$new_key" != "$old_key" && ${#new_key} -eq 44 ]] || fail "the statements key in .env did not change to a new one"
[[ ! -e "$ring/drill-marker.txt" ]] || fail "the key ring was not replaced"
compgen -G "$data/easypatch/keys.replaced-*/drill-marker.txt" >/dev/null || fail "the old key ring is not kept"
patching_answers
ok "replaced: a new statements key in .env, the old ring kept aside, the server and the engine healthy and answering together"
[[ -z $(jq -r '.. | .envCopy? // empty, .oldRing? // empty' <<<"$e") ]] || fail "the report shows paths: $e"

step_up
call 409 POST "$engine_path/replace" '{"statements":true,"keyRing":true}' >/dev/null
ok "another replacement is refused until this one is finished or rolled back"

step_up
r=$(call 202 POST "$engine_path/rollback" '{}')
id2=$(jq -r .requestId <<<"$r")
run_updater
wait_ready
wait_engine "$id2" rolled-back >/dev/null
[[ $(env_key) == "$old_key" ]] || fail "the old statements key is not back in .env"
[[ -e "$ring/drill-marker.txt" ]] || fail "the old key ring is not back"
patching_answers
ok "rolled back: the old statements key and key ring are back, and patching answers"

step_up
r=$(call 202 POST "$engine_path/replace" '{"statements":true,"keyRing":true}')
id3=$(jq -r .requestId <<<"$r")
run_updater
wait_ready
wait_engine "$id3" replaced >/dev/null
[[ $(env_key) != "$old_key" ]] || fail "the second replacement kept the old key"
step_up
r=$(call 202 POST "$engine_path/finish" '{}')
id4=$(jq -r .requestId <<<"$r")
run_updater
e=$(wait_engine "$id4" finished)
[[ $(jq -r '.last.kept' <<<"$e") == false ]] || fail "the old credentials are still marked kept: $e"
[[ -z $(compgen -G "$data/easypatch/keys.replaced-*" || true) && -z $(compgen -G "/var/lib/easyrmm-updater/engine-credentials/env.*" || true) ]] ||
  fail "the old credentials are still on the host"
patching_answers
ok "replaced again and finished: the old .env copy and the old key ring are deleted from the host, and patching answers"

# ---------------------------------------------------------------- authority
step "The certificate authority, end to end, with an EasyPatch agent's settings"
authority_path=/api/v1/settings/incident/authority
authority() { call 200 GET "$authority_path"; }
fp_of() { openssl x509 -outform der | sha256sum | cut -d' ' -f1; }
old_ca=$(fp_of <"$state/ca.pem")
# The stand-in: the settings a Linux EasyPatch agent holds when it was installed
# with EasyRMM's own authority (agent.conf's ServerCaCertificate). The EasyRMM
# agent reads and changes this file as it does the real agent's.
docker exec "$device" sh -c "mkdir -p /etc/easypatch && printf 'ServerUrl=%s\nServerCaCertificate=%s\n' '$url' '$(openssl x509 -in "$state/ca.pem" -outform der | base64 -w0)' >/etc/easypatch/agent.conf && chmod 600 /etc/easypatch/agent.conf"
patch_ca() { docker exec "$device" sh -c "sed -n 's/^ServerCaCertificate=//p' /etc/easypatch/agent.conf | base64 -d | sha256sum | cut -d' ' -f1"; }
[[ $(patch_ca) == "$old_ca" ]] || fail "the stand-in does not hold the old authority"

step_up
a=$(call 200 POST "$authority_path/begin" '{}')
new_ca=$(jq -r .new <<<"$a")
[[ $(jq -r .phase <<<"$a") == both && $(jq -r .old <<<"$a") == "$old_ca" ]] || fail "begin: $a"
ok "a new authority exists beside the old (${new_ca:0:16})"
for _ in $(seq 1 60); do
  a=$(authority)
  [[ $(jq -r '.agents.both' <<<"$a") -ge 1 ]] && break
  sleep 5
done
[[ $(jq -r '.agents.both' <<<"$a") -ge 1 && $(jq -r '.patch.old' <<<"$a") -ge 1 ]] || fail "the agent did not report both authorities and the patching agent's: $a"
ok "the agent trusts both authorities; the console counts the patching agent on the old one: $(jq -c '{agents, patch}' <<<"$a")"

step_up
call 200 POST "$authority_path/switch" '{}' >/dev/null
# The server stops by itself two seconds later and Docker starts it again.
sleep 5
wait_ready
pin=$(openssl s_client -connect "$addr:443" -servername "$host_name" </dev/null 2>/dev/null | openssl x509 -pubkey -noout |
  openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64)
curl -fsS "${resolve[@]}" --insecure --pinnedpubkey "sha256//$pin" -o "$state/ca.pem" "$url/api/agent/v1/ca.pem"
[[ $(fp_of <"$state/ca.pem") == "$new_ca" ]] || fail "the server does not serve the new authority"
ok "the server restarted and serves the new authority"
run_job switched 300

# The EasyRMM agent looks every five minutes: it gives the patching agent's
# settings the authority the engine's address is served with now.
for _ in $(seq 1 110); do
  [[ $(patch_ca) == "$new_ca" ]] && break
  sleep 5
done
[[ $(patch_ca) == "$new_ca" ]] || fail "the patching agent's authority did not follow (docker logs $device)"
for _ in $(seq 1 40); do
  a=$(authority)
  [[ $(jq -r '.patch.new' <<<"$a") -ge 1 ]] && break
  sleep 5
done
[[ $(jq -r '.patch.new' <<<"$a") -ge 1 && $(jq -r '.patch.old' <<<"$a") -eq 0 ]] || fail "the console does not count the patching agent on the new authority: $a"
ok "the patching agent's settings follow the new authority by themselves, and the console counts it"

step_up
a=$(call 200 POST "$authority_path/finish" '{}')
[[ $(jq -r .phase <<<"$a") == none && $(jq -r '.removal.old' <<<"$a") == "$old_ca" ]] || fail "finish: $a"
for _ in $(seq 1 60); do
  a=$(authority)
  [[ $(jq -r '.removal.remaining' <<<"$a") -eq 0 ]] && break
  sleep 5
done
[[ $(jq -r '.removal.remaining' <<<"$a") -eq 0 ]] || fail "the agent still lists the old authority: $a"
[[ $(docker exec "$device" grep -c "BEGIN CERTIFICATE" /var/lib/easyrmm-agent/ca.pem) -eq 1 ]] ||
  fail "the agent's CA file does not hold exactly one authority"
ok "finished: the agent took the old authority out of its trust (the console counts none that lists it)"
step_up
call 200 POST "$authority_path/remove" '{}' >/dev/null
ok "asking again is allowed and changes nothing"
run_job authority 300

# ---------------------------------------------------------------- audit
step "The audit log"
verify=$(call 200 GET /api/v1/audit/verify)
[[ $(jq -r '.firstBadId // empty' <<<"$verify") == "" ]] || fail "audit chain broken: $verify"
ok "audit chain intact: $(jq -r .checked <<<"$verify") records"
trail=$(call 200 GET '/api/v1/audit?action=job_key&limit=100' | jq -r '[.items[].action] | sort | join(" ")')
[[ "$trail" == "job_key.forget job_key.forget job_key.rotate job_key.rotate" ]] || fail "the audit log holds: $trail"
ok "the audit log holds each change: $trail"
# An action filter matches whole dotted names, so these ask for the family and pick the actions.
trail=$(call 200 GET '/api/v1/audit?action=patching&limit=100' | jq -r '[.items[].action | select(startswith("patching.engine_credentials"))] | sort | join(" ")')
[[ "$trail" == "patching.engine_credentials_finish patching.engine_credentials_replace patching.engine_credentials_replace patching.engine_credentials_rollback" ]] ||
  fail "the audit log holds for the engine's credentials: $trail"
ok "the engine's credentials: $trail"
trail=$(call 200 GET '/api/v1/audit?action=tls&limit=100' | jq -r '[.items[].action | select(startswith("tls.authority"))] | sort | join(" ")')
[[ "$trail" == "tls.authority_begin tls.authority_finish tls.authority_remove tls.authority_switch" ]] || fail "the audit log holds for the authority: $trail"
ok "the authority: $trail"
cleanup_device
step "Passed"
