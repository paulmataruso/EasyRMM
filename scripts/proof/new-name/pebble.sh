#!/bin/sh
# Starts Pebble + its mock DNS (host network) for the proof; validation hits the server's ports.
set -eu
D=${PROOF_DIR:-$(cd "$(dirname "$0")" && pwd)/work}
mkdir -p "$D"
SRV_HTTP=19080
SRV_TLS=19443
mkdir -p "$D/pebble" "$D/bin"
cat > "$D/pebble/pebble-config.json" <<EOF
{"pebble":{"listenAddress":"127.0.0.1:19400","managementListenAddress":"127.0.0.1:19401",
"certificate":"test/certs/localhost/cert.pem","privateKey":"test/certs/localhost/key.pem",
"httpPort":$SRV_HTTP,"tlsPort":$SRV_TLS,"ocspResponderURL":"","externalAccountBindingRequired":false,
"domainBlocklist":["blocked-domain.example"],"retryAfter":{"authz":1,"order":1},
"profiles":{"default":{"description":"test","validityPeriod":86400}}}}
EOF
docker rm -f nn923-challtest nn923-pebble >/dev/null 2>&1 || true
docker run -d --name nn923-challtest --network host ghcr.io/letsencrypt/pebble-challtestsrv:2.8.0 \
  -http01 "" -https01 "" -tlsalpn01 "" -doh "" -dns01 127.0.0.1:19402 -management 127.0.0.1:19403 -defaultIPv6 "" >/dev/null
docker run -d --name nn923-pebble --network host -e PEBBLE_VA_NOSLEEP=1 -e PEBBLE_WFE_NONCEREJECT=0 \
  -v "$D/pebble":/cfg:ro ghcr.io/letsencrypt/pebble:2.8.0 -config /cfg/pebble-config.json -dnsserver 127.0.0.1:19402 >/dev/null
id=$(docker create ghcr.io/letsencrypt/pebble:2.8.0)
docker cp "$id:/test/certs/pebble.minica.pem" "$D/pebble/minica.pem"
docker rm "$id" >/dev/null
echo started
