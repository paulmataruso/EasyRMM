#!/bin/sh
# Rebuild, restart the server on a fresh database, set up the console and enroll one agent.
set -eu
D=${PROOF_DIR:-$(cd "$(dirname "$0")" && pwd)/work}
mkdir -p "$D"
export PROOF_DIR="$D"
W=$(cd "$(dirname "$0")/../../.." && pwd)
S=$(cd "$(dirname "$0")" && pwd)
[ -f "$D/server.pid" ] && kill "$(cat "$D/server.pid")" 2>/dev/null || true
sleep 2
(cd "$W" && CGO_ENABLED=0 go build -o "$D/bin/easyrmm-server" ./server/cmd/easyrmm-server && CGO_ENABLED=0 go build -o "$D/bin/easyrmm-agent" ./agent/cmd/easyrmm-agent)
rm -f "$D/state.json"
mkdir -p "$D/bin"
PROOF_DIR="$D" nohup sh "$S/server.sh" > "$D/server.log" 2>&1 &
for _ in $(seq 1 60); do curl -sk https://127.0.0.1:19444/healthz >/dev/null 2>&1 && break; sleep 1; done
sleep 3
cd "$S"
python3 a_setup.py
python3 b_token.py
curl -sk https://127.0.0.1:19401/roots/0 > "$D/pebble-root.pem"
curl -sk https://127.0.0.1:19443/api/agent/v1/ca.pem > "$D/easyrmm-ca.pem"
sh agent_up.sh "$(python3 -c "import json;print(json.load(open('$D/state.json'))['secret_token'])")"
