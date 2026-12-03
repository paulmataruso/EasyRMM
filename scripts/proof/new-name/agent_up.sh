#!/bin/sh
set -eu
D=${PROOF_DIR:-$(cd "$(dirname "$0")" && pwd)/work}
mkdir -p "$D"
TOKEN=$1
docker rm -f nn923-agent >/dev/null 2>&1 || true
docker run -d --name nn923-agent --network host \
  --add-host rmm.easyrmm.test:127.0.0.1 --add-host mesh.rmm.easyrmm.test:127.0.0.1 \
  -v "$D/bin":/opt/bin:ro -v "$D":/proof:ro \
  -e SSL_CERT_FILE=/proof/pebble-root.pem \
  ubuntu:24.04 sleep 86400 >/dev/null
docker exec nn923-agent /opt/bin/easyrmm-agent enroll --server https://127.0.0.1:19443 --token "$TOKEN" --ca-file /proof/easyrmm-ca.pem
docker exec -d nn923-agent sh -c '/opt/bin/easyrmm-agent run > /var/log/agent.log 2>&1'
echo agent started
