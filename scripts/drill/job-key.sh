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
# 5. The audit chain verifies and holds a record of each change.
#
# Needs root (setup.sh sets the data directories' owners), Docker Compose,
# curl, jq, openssl, and network access for the device container's packages.
# See lib.sh for the ports it uses.
set -Eeuo pipefail
# shellcheck source=scripts/drill/lib.sh
source "$(dirname "$0")/lib.sh"

drill_workdir "${1:?usage: job-key.sh WORKDIR}"
device_image=${DRILL_DEVICE_IMAGE:-debian:13}
device="$COMPOSE_PROJECT_NAME-device"
cleanup_device() { docker rm -f "$device" >/dev/null 2>&1 || true; }

# ---------------------------------------------------------------- source
step "Host: setup.sh and the Compose stack on $addr"
stack_up "$work/host"
ok "certificate authority saved"

step "Real state: setup, an administrator with an authenticator, an agent, a job"
first_admin
ok "administrator signed in with an authenticator"
org=$(call 200 GET /api/v1/organizations | jq -r '.items[0].id')
site=$(call 201 POST "/api/v1/organizations/$org/sites" '{"name":"Drill site","timezone":"UTC"}' | jq -r .id)
token=$(call 201 POST "/api/v1/sites/$site/enrollment-tokens" '{"name":"Drill","expiresInDays":1}' | jq -r .secret)

cleanup_device
docker run -d --name "$device" --hostname drill-device --network host \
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
ok "the same device, never enrolled again, runs jobs signed with key $g3"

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

# ---------------------------------------------------------------- audit
step "The audit log"
verify=$(call 200 GET /api/v1/audit/verify)
[[ $(jq -r '.firstBadId // empty' <<<"$verify") == "" ]] || fail "audit chain broken: $verify"
ok "audit chain intact: $(jq -r .checked <<<"$verify") records"
trail=$(call 200 GET '/api/v1/audit?action=job_key&limit=100' | jq -r '[.items[].action] | sort | join(" ")')
[[ "$trail" == "job_key.forget job_key.forget job_key.rotate job_key.rotate" ]] || fail "the audit log holds: $trail"
ok "the audit log holds each change: $trail"
cleanup_device
step "Passed"
