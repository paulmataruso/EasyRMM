#!/usr/bin/env bash
# Tests setup.sh's log store settings (ADR-0060): a fresh install makes the
# store's three passwords in .env; an upgrade of an rc.15 .env, which has none,
# adds them; a second upgrade changes nothing; values already set are kept;
# the logs root's database directory is made for the image's postgres user.
# Runs in a copy of deploy/ under a temporary directory, as a release unpacks
# it. Also checks the Compose file: the store is a service of every
# deployment, and the server's connection strings are built from the
# passwords (where docker compose is here).
#
#   sudo deploy/scripts/setup-logs_test.sh
set -euo pipefail

[[ $(id -u) -eq 0 ]] || { echo "run it as root (sudo): setup.sh makes directories for other users" >&2; exit 1; }
here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/var/tmp}/setup-logs-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
chmod 0755 "$work"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
expect() { [[ "$2" == "$3" ]] || fail "$1: got '$3', want '$2'"; }

# A df that reports no room, so that setup.sh writes no 2 GiB ballast here.
mkdir "$work/bin"
printf '#!/bin/sh\nprintf "Avail\\n1\\n"\n' > "$work/bin/df"
chmod 0755 "$work/bin/df"

d="$work/release"
mkdir -p "$d/deploy/scripts"
cp "$here/../.env.example" "$d/deploy/"
cp "$here/../docker-compose.yml" "$d/deploy/"
cp "$here/setup.sh" "$here/setup-mail.sh" "$here/upgrade-stop.sh" "$d/deploy/scripts/"
chmod -R a+rX "$d"
data="$d/data"
logs_root="$d/data-logs"

setup() {
  (cd "$d/deploy" && PATH="$work/bin:$PATH" ./scripts/setup.sh "$@" --no-updater) > "$d/out" 2> "$d/err" < /dev/null
}
env_of() { sed -n "s/^$1=//p" "$d/deploy/.env" | tail -n 1; }
keys=(EASYRMM_LOGS_DB_SUPERUSER_PASSWORD EASYRMM_LOGS_DB_OWNER_PASSWORD EASYRMM_LOGS_DB_APP_PASSWORD)
# every_secret LABEL: all three are 64 hex digits and differ from each other.
every_secret() {
  local k seen=""
  for k in "${keys[@]}"; do
    [[ "$(env_of "$k")" =~ ^[0-9a-f]{64}$ ]] || fail "$1: $k is not 64 hex digits"
    seen+="$(env_of "$k")"$'\n'
  done
  expect "$1: the three differ" 3 "$(printf '%s' "$seen" | sort -u | wc -l)"
}

# --- A fresh install ----------------------------------------------------------
setup --hostname 127.0.0.1 --data-root "$data" || fail "install: $(cat "$d/err")"
every_secret "install"
expect "install: the store's directory" "0:0 755" "$(stat -c '%u:%g %a' "$logs_root")"
expect "install: its database directory" "70:70 700" "$(stat -c '%u:%g %a' "$logs_root/postgres")"
expect "install: .env's mode" 600 "$(stat -c '%a' "$d/deploy/.env")"
grep -q '^COMPOSE_PROFILES=.*logs' "$d/deploy/.env" && fail "install: .env turns a profile on for the store"
grep -q '^EASYRMM_LOGS_DATABASE' "$d/deploy/.env" && fail "install: .env holds connection strings, which the updater's rules refuse and Compose builds"

# --- An rc.15 .env: none of the keys -------------------------------------------
sed -i '/^EASYRMM_LOGS_DB_/d' "$d/deploy/.env"
setup --upgrade || fail "upgrade: $(cat "$d/err")"
every_secret "upgrade"
for k in "${keys[@]}"; do grep -qF "Added $k to .env." "$d/out" || fail "upgrade: no word that $k was added"; done

# --- A second upgrade changes nothing ---------------------------------------------
cp "$d/deploy/.env" "$work/env.before"
setup --upgrade || fail "second upgrade: $(cat "$d/err")"
cmp -s "$work/env.before" "$d/deploy/.env" || fail "second upgrade: .env changed: $(diff "$work/env.before" "$d/deploy/.env")"
grep -q 'to .env' "$d/out" && fail "second upgrade: it says it added something: $(cat "$d/out")"

# --- Values already set are kept; an empty one is filled -----------------------
sed -i 's/^EASYRMM_LOGS_DB_APP_PASSWORD=.*/EASYRMM_LOGS_DB_APP_PASSWORD=chosen-by-the-operator/' "$d/deploy/.env"
sed -i 's/^EASYRMM_LOGS_DB_OWNER_PASSWORD=.*/EASYRMM_LOGS_DB_OWNER_PASSWORD=/' "$d/deploy/.env"
super_before=$(env_of EASYRMM_LOGS_DB_SUPERUSER_PASSWORD)
setup --upgrade || fail "kept: $(cat "$d/err")"
expect "kept: the operator's value" chosen-by-the-operator "$(env_of EASYRMM_LOGS_DB_APP_PASSWORD)"
expect "kept: the superuser's" "$super_before" "$(env_of EASYRMM_LOGS_DB_SUPERUSER_PASSWORD)"
[[ "$(env_of EASYRMM_LOGS_DB_OWNER_PASSWORD)" =~ ^[0-9a-f]{64}$ ]] || fail "kept: the empty owner password was not filled"

# --- Compose: a service of every deployment; the strings built from the passwords ---
if docker compose version > /dev/null 2>&1; then
  env_file="$work/compose.env"
  {
    printf 'EASYRMM_PUBLIC_URL=https://x.example.com\nEASYRMM_SECRET_KEY=x\nEASYRMM_DB_APP_PASSWORD=a\nEASYRMM_DB_OWNER_PASSWORD=b\nPOSTGRES_PASSWORD=c\n'
    printf 'EASYPATCH_DB_OWNER_PASSWORD=d\nEASYPATCH_DB_APP_PASSWORD=e\nEASYRMM_PATCHING_KEY=f\n'
    printf 'EASYRMM_LOGS_DB_APP_PASSWORD=AAA\nEASYRMM_LOGS_DB_OWNER_PASSWORD=OOO\n'
  } > "$env_file"
  cfg=$(cd "$d/deploy" && COMPOSE_PROFILES='' docker compose --env-file "$env_file" config --format json) || fail "compose config failed"
  expect "compose: the store runs without a profile" true "$(jq -r '.services | has("logs-postgres")' <<< "$cfg")"
  expect "compose: the server's string" 'postgres://easyrmm_logs_app:AAA@127.0.0.1:15433/easyrmm_logs?sslmode=disable' \
    "$(jq -r '.services.server.environment.EASYRMM_LOGS_DATABASE_URL' <<< "$cfg")"
  expect "compose: the migration string" 'postgres://easyrmm_logs_owner:OOO@127.0.0.1:15433/easyrmm_logs?sslmode=disable' \
    "$(jq -r '.services.server.environment.EASYRMM_LOGS_DATABASE_MIGRATION_URL' <<< "$cfg")"
  expect "compose: the store's superuser and app passwords reach it" AAA \
    "$(jq -r '.services["logs-postgres"].environment.EASYRMM_LOGS_DB_APP_PASSWORD' <<< "$cfg")"
else
  echo "docker compose is not here: the Compose checks were skipped" >&2
fi

if [[ $failures -gt 0 ]]; then
  echo "setup.sh's log store settings: ${failures} failed" >&2
  exit 1
fi
echo "setup.sh's log store settings: ok"
