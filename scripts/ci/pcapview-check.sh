#!/usr/bin/env bash
# Builds the packet viewer image and runs it as docker-compose.yml does: no
# network, a read-only root, no capability, the capture folder read-only and
# the socket folder shared. Then asks its sharkd about a fixture of DNS and
# HTTP over TCP (ADR-0110).
#
#   scripts/ci/pcapview-check.sh [image]      # builds easyrmm-pcapview:ci when no image is given
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
image=${1:-}
if [ -z "$image" ]; then
  image=easyrmm-pcapview:ci
  docker build -f "$root/docker/pcapview/Dockerfile" -t "$image" "$root/docker/pcapview"
fi

work=$(mktemp -d)
name=pcapview-check-$$
cleanup() {
  docker rm -f "$name" > /dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/captures" "$work/run"
cp "$root/server/internal/capture/testdata/sample.pcap" "$work/captures/a.cap"
chmod 0755 "$work" "$work/captures"
chmod 0644 "$work/captures/a.cap"
chmod 0777 "$work/run"

docker run -d --name "$name" --network none --read-only --tmpfs /tmp:size=64m,mode=1777 \
  --cap-drop ALL --security-opt no-new-privileges:true --pids-limit 256 --memory 1g \
  -u 65532:65532 -v "$work/captures:/captures:ro" -v "$work/run:/run/pcapview" "$image" > /dev/null

for _ in $(seq 1 30); do
  [ -S "$work/run/sharkd.sock" ] && break
  sleep 1
done
if [ ! -S "$work/run/sharkd.sock" ]; then
  docker logs "$name" >&2 || true
  echo "pcapview: sharkd made no socket" >&2
  exit 1
fi
# The socket belongs to the container's user (65532), as in the deployment, where the server runs as that user; the runner's own
# user may not connect to it.
if [ -w "$work/run/sharkd.sock" ]; then
  python3 "$root/scripts/ci/pcapview_probe.py" "$work/run/sharkd.sock"
else
  sudo python3 "$root/scripts/ci/pcapview_probe.py" "$work/run/sharkd.sock"
fi
# It stays up: the entrypoint watches sharkd.
sleep 3
[ "$(docker inspect -f '{{.State.Running}}' "$name")" = true ]
