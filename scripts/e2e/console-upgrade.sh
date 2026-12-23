#!/usr/bin/env bash
# The console upgrade test (make e2e-upgrade; CI's "Console upgrade" job): the
# last published release, installed from its own bundle with its own setup.sh
# on this machine, upgraded to the build under test from its own web console,
# as an administrator does it.
#
#  1. The build's bundle and manifest (ci.yml's "Edge bundle and manifest") are
#     offered to the deployment as a published build: its two images in a
#     registry on loopback, its manifest attested by a Sigstore instance made
#     for the run, in a directory.
#  2. The previous release is installed. Its updater is that release's own
#     source built with the tag updatertest, which trusts the run's instance and
#     reads that directory; nothing else in it differs, and release builds have
#     no such switch (bundle.sh refuses the tag). Everything else is what the
#     release ships, its systemd units included.
#  3. Playwright (web/e2e-upgrade/) sets the deployment up in the old console,
#     enrolls a Linux machine, writes some records, then asks for the upgrade
#     on Settings → Updates and follows it. The console writes a request, the
#     host's path unit starts the updater, and the updater upgrades.
#  4. Checked from the host: every container healthy, on the new images, the
#     database's migrations applied, the new updater installed.
#
# It installs EasyRMM on this machine as root and leaves nothing of an earlier
# install alone, so it runs only on a disposable one: CI's, or one you say is
# with EASYRMM_DISPOSABLE_HOST=1. It needs Docker, systemd, Go, oras, jq,
# Playwright's Chromium, root or sudo, and ports 80, 443, 4443 and 5000 free.
#
#   CONSOLE_UPGRADE_PREVIOUS           the last release's tag (easyrmm-v1.2.3)
#   CONSOLE_UPGRADE_PREVIOUS_MANIFEST  its manifest, already verified against
#                                      its attestation
#   CONSOLE_UPGRADE_TARGET             the build under test (v1.2.4-edge.7.1)
#   CONSOLE_UPGRADE_TARGET_DIR         its bundle and manifest (bundle.sh)
#   CONSOLE_UPGRADE_SERVER_LAYOUT      its server image, an OCI layout tarball
#   CONSOLE_UPGRADE_PCAPVIEW_LAYOUT    its packet viewer's, likewise
set -euo pipefail

root=$(cd "$(dirname "$0")/../.." && pwd)
previous=${CONSOLE_UPGRADE_PREVIOUS:?the last release tag}
previous_manifest=${CONSOLE_UPGRADE_PREVIOUS_MANIFEST:?the last release manifest}
target=${CONSOLE_UPGRADE_TARGET:?the version under test}
target_dir=${CONSOLE_UPGRADE_TARGET_DIR:?the directory of its bundle and manifest}
server_layout=${CONSOLE_UPGRADE_SERVER_LAYOUT:?the server image layout}
pcapview_layout=${CONSOLE_UPGRADE_PCAPVIEW_LAYOUT:?the packet viewer image layout}
previous_version=${previous#easyrmm-}
repository=${GITHUB_REPOSITORY:-paulmataruso/EasyRMM}

registry=127.0.0.1:5000
registry_name=easyrmm-e2e-upgrade-registry
registry_image=registry:3@sha256:82f6ff4a7f982960c8aa51617fea3aabc485df6e55cce80d22deb1de36f1bc3c
host=easyrmm-e2e-upgrade-linux
hostname=upgrade-linux-01
host_image=easyrmm-e2e-upgrade/linux:local
public=https://127.0.0.1
install=/opt/easyrmm
data=/srv/easyrmm
status=$data/updater/status
releases=/var/lib/easyrmm-updater-test/releases
work=$(mktemp -d)
installed=false

as_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}
step() { printf '\n=== %s\n' "$*"; }
die() {
  echo "console-upgrade: $*" >&2
  exit 1
}
# The deployment the updater names now: the previous release's, then the new one.
deployment() { as_root sed -n 's/^deployment = //p' /etc/easyrmm/updater.conf; }
compose() {
  local dir
  dir=$(deployment)
  [ -n "$dir" ] || dir=$install/easyrmm-$previous_version/deploy
  (cd "$dir" && as_root docker compose "$@")
}

diagnose() {
  set +e
  echo "--- deployment: $(deployment)" >&2
  as_root ss -ltnp >&2
  docker ps -a --format '{{.Names}} {{.Status}} {{.Image}}' >&2
  for service in $(compose ps -a --services); do
    echo "--- $service log (last 80 lines)" >&2
    compose logs --no-color --tail 80 "$service" >&2
  done
  echo "--- the updater's journal" >&2
  as_root journalctl -u easyrmm-updater.service -u easyrmm-updater-requests.service -u easyrmm-updater-requests.path \
    -t easyrmm-updater --no-pager -n 200 >&2
  for f in status.json request.json releases.json; do
    echo "--- $f" >&2
    as_root cat "$status/$f" >&2
  done
  if docker inspect "$host" > /dev/null 2>&1; then
    echo "--- the machine's agent (last 80 lines)" >&2
    docker exec "$host" journalctl -u easyrmm-agent --no-pager -n 80 >&2
  fi
}

cleanup() {
  code=$?
  set +e
  if [ "$code" -ne 0 ] && [ "$installed" = true ]; then
    diagnose
  fi
  docker rm -f -v "$host" "$registry_name" > /dev/null 2>&1
  git -C "$root" worktree remove --force "$work/previous-source" > /dev/null 2>&1
  as_root rm -rf "$work"
  exit "$code"
}
trap cleanup EXIT

[ "${GITHUB_ACTIONS:-}" = true ] || [ "${EASYRMM_DISPOSABLE_HOST:-}" = 1 ] ||
  die "this installs EasyRMM on the machine as root: run it on a disposable one only, with EASYRMM_DISPOSABLE_HOST=1"
for path in /etc/easyrmm "$data" "$install" /var/lib/easyrmm-updater /var/lib/easyrmm-updater-test; do
  as_root test ! -e "$path" || die "$path exists: this machine has EasyRMM on it, and the test would take it over"
done
[ -d /run/systemd/system ] || die "this machine does not run systemd, which the updater needs"
for tool in docker go git curl jq oras openssl ss npx make; do
  command -v "$tool" > /dev/null || die "$tool is required"
done
arch=$(go env GOHOSTARCH)

# --- The build under test, as a published one ----------------------------------
step "Offering $target as a published build"
docker run -d --name "$registry_name" -p "$registry:5000" "$registry_image" > /dev/null
for _ in $(seq 1 60); do
  curl -fsS "http://$registry/v2/" > /dev/null 2>&1 && break
  sleep 1
done
manifest_name=easyrmm-$target-manifest.json
bundle_name=easyrmm-$target-deploy.tar.gz
manifest=$target_dir/$manifest_name
[ -f "$manifest" ] && [ -f "$target_dir/$bundle_name" ] || die "$target_dir has no bundle and manifest of $target"

server_pin=$(jq -r .easyrmm.image "$manifest")
server_repo=${server_pin%:*@*}
owner=${server_repo%/easyrmm-server}
server_digest=${server_pin##*@}
pcapview_pin=$(jq -r --arg repo "$owner/easyrmm-pcapview:" '.images[] | select(startswith($repo))' "$manifest")
[ -n "$pcapview_pin" ] || die "the manifest names no packet viewer image"

# The layouts, unchanged and by their digests, as CI's publish job pushes them.
push() { # layout-tarball name pin
  local digest=${3##*@} tag
  tag=${3%@*}
  tag=${tag##*:}
  "$root/scripts/ci/check-oci-layout.sh" "$1" "$digest" "$work/layout-$2"
  oras cp --to-plain-http --from-oci-layout "$work/layout-$2@$digest" "$registry/$2:$tag" > /dev/null
  [ "$(oras resolve --plain-http "$registry/$2:$tag")" = "$digest" ] || die "$2 is not $digest in the registry"
  rm -rf "$work/layout-$2"
}
push "$server_layout" easyrmm-server "$server_pin"
push "$pcapview_layout" easyrmm-pcapview "$pcapview_pin"

# build_updater SOURCE VERSION OUT: the updater's test build of a checkout.
build_updater() {
  (cd "$1" && CGO_ENABLED=0 GOOS=linux GOARCH="$arch" go build -tags updatertest -trimpath -buildvcs=false \
    -ldflags "-s -w -X main.Version=$2" -o "$3" ./updater/cmd/easyrmm-updater)
}

# The bundle, with its two images in the run's registry and the updater's test
# build; the manifest says so, and is attested as it stands then.
mkdir "$work/target" "$work/offer"
tar -xzpf "$target_dir/$bundle_name" -C "$work/target"
tree=$work/target/easyrmm-$target
build_updater "$root" "$target" "$work/updater-target"
install -m 0755 "$work/updater-target" "$tree/deploy/updater/easyrmm-updater-linux-$arch"
sed -i "s|^EASYRMM_IMAGE=.*|EASYRMM_IMAGE=$registry/easyrmm-server|" "$tree/deploy/.env.example"
sed -i "s|image: $owner/easyrmm-pcapview:|image: $registry/easyrmm-pcapview:|" "$tree/deploy/docker-compose.yml"
grep -q "image: $registry/easyrmm-pcapview:" "$tree/deploy/docker-compose.yml" ||
  die "could not point the bundle's packet viewer at the run's registry"
tar --sort=name --owner=0 --group=0 --numeric-owner --format=gnu -C "$work/target" -cf - "easyrmm-$target" |
  gzip -n > "$work/offer/$bundle_name"
jq --arg sha256 "$(sha256sum "$work/offer/$bundle_name" | cut -d' ' -f1)" --arg from "$owner/" --arg to "$registry/" '
  def local: if startswith($from + "easyrmm-server:") or startswith($from + "easyrmm-pcapview:")
    then $to + ltrimstr($from) else . end;
  .bundle.sha256 = $sha256 | .easyrmm.image |= local | .images |= (map(local) | sort)' \
  "$manifest" > "$work/offer/$manifest_name"
(cd "$root" && go run ./updater/internal/release/releasetest/attest "$work/offer/$manifest_name" "$work/trusted-root.json")

# --- The previous release ------------------------------------------------------
step "Installing $previous_version from its release bundle"
previous_bundle=easyrmm-$previous_version-deploy.tar.gz
curl -fsSL --retry 3 -o "$work/$previous_bundle" \
  "https://github.com/$repository/releases/download/$previous/$previous_bundle"
[ "$(sha256sum "$work/$previous_bundle" | cut -d' ' -f1)" = "$(jq -r .bundle.sha256 "$previous_manifest")" ] ||
  die "$previous_bundle is not the one its manifest names"
git -C "$root" worktree add --quiet --detach "$work/previous-source" "$previous"
build_updater "$work/previous-source" "$previous_version" "$work/updater-previous"

# GitHub's runners leave /opt writable by everyone, which no server does, and the
# updater refuses to unpack a version under a directory others than root can
# change.
as_root chown root:root /opt
as_root chmod go-w /opt
as_root install -d -m 0755 "$install" /etc/easyrmm /etc/easyrmm/updater-test /var/lib/easyrmm-updater-test "$releases"
as_root tar -xzf "$work/$previous_bundle" -C "$install"
previous_deploy=$install/easyrmm-$previous_version/deploy
as_root install -m 0755 "$work/updater-previous" "$previous_deploy/updater/easyrmm-updater-linux-$arch"
as_root install -m 0644 "$work/trusted-root.json" /etc/easyrmm/updater-test/trusted-root.json
as_root install -m 0644 "$work/offer/"* "$releases/"

https_listen=$("$root/scripts/ci/edge-listen.sh")
installed=true
(cd "$previous_deploy" && as_root ./scripts/setup.sh --hostname 127.0.0.1 --ip-addresses 127.0.0.1 < /dev/null)
as_root sed -i "s|^EASYRMM_LISTEN_HTTPS=.*|EASYRMM_LISTEN_HTTPS=$https_listen|" "$previous_deploy/.env"
# An edge build is offered only on the edge channel: an operator's own setting.
as_root sed -i 's/^channel = .*/channel = edge/' /etc/easyrmm/updater.conf
compose pull --quiet
compose up -d --quiet-pull

# healthy VERSION: every service of the deployment running, healthy where it has
# a health check (the packet viewer has none), and the server saying it is that
# version.
healthy() {
  local states
  for _ in $(seq 1 180); do
    states=$(compose ps --format '{{.Service}} {{.State}} {{.Health}}')
    if [ -n "$states" ] && ! grep -qvE ' running (healthy)?$' <<< "$states"; then
      compose exec -T server easyrmm-server version | grep -qF "$1" || die "the server does not report $1"
      echo "Every service runs, healthy where checked, and the server is $1:"
      echo "$states"
      return
    fi
    sleep 5
  done
  printf '%s\n' "$states" >&2
  die "the deployment of $1 did not turn healthy"
}
healthy "$previous_version"
as_root systemctl is-active --quiet easyrmm-updater-requests.path ||
  die "setup.sh did not start easyrmm-updater-requests.path: the console cannot reach the updater"
# The timer's run, which lists what the channel offers for the console.
as_root systemctl start easyrmm-updater.service
if ! as_root test -e "$status/status.json"; then
  # Releases up to 1.0.0-rc.49 write no status until their first attempt, so
  # their console offers no upgrade on a fresh install. Write the little such
  # an attempt would have; a later release must write it itself.
  if "$root/scripts/release/version.sh" newer "$previous_version" v1.0.0-rc.49; then
    die "$previous_version wrote no status.json: its console says no updater is installed"
  fi
  echo "::warning::$previous_version writes no status.json before its first upgrade: written by the test."
  printf '{"running":"%s","channel":"edge","updated":"%s"}\n' "$previous_version" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" |
    as_root tee "$status/status.json" > /dev/null
  as_root chmod 0644 "$status/status.json"
fi

# --- The machine and the story ---------------------------------------------------
step "Upgrading to $target from the console"
docker build -q -t "$host_image" "$root/scripts/e2e/bundle-host" > /dev/null
docker run -d --name "$host" --hostname "$hostname" --network host --privileged --cgroupns=private \
  --tmpfs /run --tmpfs /run/lock "$host_image" > /dev/null
for _ in $(seq 1 60); do
  state=$(docker exec "$host" systemctl is-system-running 2> /dev/null || true)
  case $state in running | degraded) break ;; esac
  sleep 1
done
case $state in running | degraded) ;; *) die "systemd did not start on the machine ($state)" ;; esac

spki=$(openssl s_client -connect 127.0.0.1:443 < /dev/null 2> /dev/null | openssl x509 -pubkey -noout |
  openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64)
[ -n "$spki" ] || die "could not read the server's certificate"
setup_token=$(as_root cat "$data/server/setup-token")
(cd "$root/web" && EASYRMM_UPGRADE_URL=$public EASYRMM_UPGRADE_SPKI=$spki EASYRMM_UPGRADE_SETUP_TOKEN=$setup_token \
  EASYRMM_UPGRADE_HOST=$host EASYRMM_UPGRADE_HOSTNAME=$hostname \
  EASYRMM_UPGRADE_FROM=$previous_version EASYRMM_UPGRADE_TO=$target \
  npx playwright test -c playwright.upgrade.config.ts)

# --- What the host shows ----------------------------------------------------------
step "Checking the upgraded deployment"
[ "$(deployment)" = "$install/easyrmm-$target/deploy" ] || die "the updater's deployment is $(deployment), not $target's"
healthy "$target"
image=$(docker inspect -f '{{.Config.Image}}' "$(compose ps -q server)")
case $image in *"@$server_digest") ;; *) die "the server runs $image, not $server_digest" ;; esac
newest=$(find "$root/server/migrations" -name '*.sql' -printf '%f\n' | sort | tail -n 1)
newest=$((10#${newest%%_*}))
applied=$(compose exec -T -u postgres postgres psql -p 15432 -d easyrmm -At -v ON_ERROR_STOP=1 \
  -c 'SELECT max(version_id) FROM goose_db_version WHERE is_applied')
[ "$applied" = "$newest" ] || die "the database is at migration $applied, the build's newest is $newest"
echo "The database is at the build's newest migration, $newest."
as_root test ! -e "$status/hold" || die "the server is still held"
as_root easyrmm-updater version | grep -qF "$target (TEST BUILD" || die "the updater did not replace itself with $target's"

# A host with no status yet (a fresh install) gets one from the timer's run, so
# that its console offers upgrades at all.
as_root rm "$status/status.json"
as_root systemctl start easyrmm-updater.service
# shellcheck disable=SC2016 # $v is jq's
as_root jq -e --arg v "$target" '.running == $v' "$status/status.json" > /dev/null ||
  die "the updater's run wrote no status for a host without one"

echo
echo "The console upgrade test passed: $previous_version to $target."
