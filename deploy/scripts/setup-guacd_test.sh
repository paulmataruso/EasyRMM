#!/usr/bin/env bash
# Tests setup.sh's choice of the Hyper-V console gateway's network (ADR-0104):
# a fresh install and an upgrade of an older .env, which has none, get a /29
# that meets no route and no Docker network on the host; a taken one moves it
# to the next of the list; a subnet already in .env is kept; a second upgrade
# changes nothing. Runs in a copy of deploy/ under a temporary directory, with
# fake `ip` and `docker` commands, so it reads nothing of this host's network.
#
#   sudo deploy/scripts/setup-guacd_test.sh
set -euo pipefail

[[ $(id -u) -eq 0 ]] || { echo "run it as root (sudo): setup.sh makes directories for other users" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/var/tmp}/setup-guacd-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
chmod 0755 "$work"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
expect() { [[ "$2" == "$3" ]] || fail "$1: got '$3', want '$2'"; }

# A df that reports no room, so that setup.sh writes no 2 GiB ballast here.
mkdir "$work/bin"
printf '#!/bin/sh\nprintf "Avail\\n1\\n"\n' > "$work/bin/df"
# ip: the routes in $FAKE_ROUTES (one CIDR per line); addresses: none.
cat > "$work/bin/ip" << 'EOF'
#!/bin/sh
case "$*" in
  *route*) for r in $FAKE_ROUTES; do echo "$r dev x scope link"; done ;;
esac
EOF
# docker: the networks in $FAKE_DOCKER_NETS ("name=cidr"), for `network ls -q`
# and `network inspect --format`.
cat > "$work/bin/docker" << 'EOF'
#!/bin/sh
case "$*" in
  "network ls -q") for n in $FAKE_DOCKER_NETS; do echo "${n%%=*}"; done ;;
  network\ inspect*) for n in $FAKE_DOCKER_NETS; do echo "${n%%=*} ${n#*=} "; done ;;
esac
EOF
chmod 0755 "$work/bin/df" "$work/bin/ip" "$work/bin/docker"

d="$work/release"
mkdir -p "$d/deploy/scripts"
cp "$here/../.env.example" "$d/deploy/"
cp "$here/../docker-compose.yml" "$d/deploy/"
cp "$here/setup.sh" "$here/setup-mail.sh" "$here/upgrade-stop.sh" "$d/deploy/scripts/"
chmod -R a+rX "$d"
data="$d/data"

setup() {
  (cd "$d/deploy" && PATH="$work/bin:$PATH" ./scripts/setup.sh "$@" --no-updater) > "$d/out" 2> "$d/err" < /dev/null
}
env_of() { sed -n "s/^$1=//p" "$d/deploy/.env" | tail -n 1; }
unset_guacd() { sed -i '/^EASYRMM_GUACD_/d' "$d/deploy/.env"; }

# --- A fresh install on a host with nothing in the way ---------------------------
export FAKE_ROUTES="172.16.0.0/24 172.17.0.0/16" FAKE_DOCKER_NETS=""
setup --hostname 127.0.0.1 --data-root "$data" || fail "install: $(cat "$d/err")"
expect "install: subnet" 172.31.254.0/29 "$(env_of EASYRMM_GUACD_SUBNET)"
expect "install: gateway" 172.31.254.1 "$(env_of EASYRMM_GUACD_GATEWAY)"
expect "install: address" 172.31.254.2 "$(env_of EASYRMM_GUACD_ADDRESS)"

# --- An older .env, the first candidate taken by a route ---------------------------
unset_guacd
export FAKE_ROUTES="172.31.0.0/16"
setup --upgrade || fail "route: $(cat "$d/err")"
expect "route: moved to the next" 172.30.254.0/29 "$(env_of EASYRMM_GUACD_SUBNET)"
expect "route: gateway" 172.30.254.1 "$(env_of EASYRMM_GUACD_GATEWAY)"

# --- A second upgrade changes nothing, even though a route now meets it ------------
cp "$d/deploy/.env" "$work/env.before"
export FAKE_ROUTES="172.30.254.0/24"
setup --upgrade || fail "second upgrade: $(cat "$d/err")"
cmp -s "$work/env.before" "$d/deploy/.env" || fail "second upgrade: .env changed"

# --- Docker networks count too; the deployment's own guacd network does not --------
unset_guacd
export FAKE_ROUTES="" FAKE_DOCKER_NETS="a_default=172.31.254.0/24 b_default=172.30.254.5/30 easyrmm_guacd=172.29.254.0/29"
setup --upgrade || fail "docker: $(cat "$d/err")"
expect "docker: skips both taken, takes the one that is the deployment's own" 172.29.254.0/29 "$(env_of EASYRMM_GUACD_SUBNET)"

# --- An operator's subnet is kept ---------------------------------------------------
sed -i 's|^EASYRMM_GUACD_SUBNET=.*|EASYRMM_GUACD_SUBNET=10.99.0.0/29|' "$d/deploy/.env"
export FAKE_ROUTES="10.99.0.0/16"
setup --upgrade || fail "kept: $(cat "$d/err")"
expect "kept: subnet" 10.99.0.0/29 "$(env_of EASYRMM_GUACD_SUBNET)"

# --- Everything taken: setup.sh refuses and says what to do ---------------------------
unset_guacd
export FAKE_ROUTES="172.16.0.0/12 10.0.0.0/8 192.168.0.0/16"
if setup --upgrade; then fail "all taken: setup.sh went on"; else
  grep -q 'EASYRMM_GUACD_SUBNET' "$d/err" || fail "all taken: no word on what to set: $(cat "$d/err")"
fi

if [[ $failures -gt 0 ]]; then
  echo "setup.sh's guacd network: ${failures} failed" >&2
  exit 1
fi
echo "setup.sh's guacd network: ok"
