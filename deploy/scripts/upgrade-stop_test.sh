#!/usr/bin/env bash
# Tests upgrade-stop.sh, which setup.sh --upgrade uses to refuse a jump over a
# required upgrade stop (ADR-0052): the version order, the stop file, and where
# the running version comes from (the updater's word, or the old .env's). It
# needs no root and no Docker: without a running server, .env's version is used.
#
#   deploy/scripts/upgrade-stop_test.sh
set -uo pipefail

here=$(cd "$(dirname "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/var/tmp}/upgrade-stop-test.XXXXXX")
trap 'rm -rf -- "$work"' EXIT
die() { echo "$*" >&2; exit 1; }
# A docker that is not there: the running server cannot be asked.
docker() { return 1; }
# shellcheck source-path=SCRIPTDIR source=upgrade-stop.sh
. "$here/upgrade-stop.sh"

failures=0
fail() { echo "FAIL: $*" >&2; failures=$((failures + 1)); }
expect() { [[ "$2" == "$3" ]] || fail "$1: got '$3', want '$2'"; }

# The order, as the updater's own tests have it.
expect "rc.4 < rc.4.edge" -1 "$(version_cmp 1.0.0-rc.4 1.0.0-rc.4.edge.412.1)"
expect "rc.4.edge < rc.5" -1 "$(version_cmp 1.0.0-rc.4.edge.412.1 1.0.0-rc.5)"
expect "rc.5 < release" -1 "$(version_cmp 1.0.0-rc.5 1.0.0)"
expect "release < edge after it" -1 "$(version_cmp 1.0.0 1.0.1-edge.415.1)"
expect "edge < rc after it" -1 "$(version_cmp 1.0.1-edge.415.1 1.0.1-rc.1)"
expect "rc < release after it" -1 "$(version_cmp 1.0.1-rc.1 1.0.1)"
expect "rc.10 > rc.9" 1 "$(version_cmp 1.0.0-rc.10 1.0.0-rc.9)"
expect "minor" 1 "$(version_cmp v1.2.0 1.1.9)"
expect "same, with a v" 0 "$(version_cmp v1.0.0-rc.5 1.0.0-rc.5)"

stop="$work/upgrade-from"
printf '# the release that must run first\n1.0.0-rc.5\n' > "$stop"

# check runs check_upgrade_stop in a subshell, so die does not end this script.
check() { (check_upgrade_stop "$@" 2>&1); }
ok() { local out; out=$(check "$@") || { fail "$1 / $2 / ${EASYRMM_UPGRADE_FROM:-}: refused: $out"; return; }; }
refused() { local want=$1; shift; local out; if out=$(check "$@"); then fail "not refused: $*"; elif [[ "$out" != *"$want"* ]]; then fail "wrong message for $*: $out"; fi; }

# The old .env's version, with the server stopped.
refused "1.0.0-rc.3 runs: install 1.0.0-rc.5 first" "$stop" 1.0.0-rc.3
refused "install 1.0.0-rc.5 first" "$stop" 1.0.0-rc.4.edge.9.1
ok "$stop" 1.0.0-rc.5
ok "$stop" 1.0.0-rc.12@sha256:abc
ok "$stop" 1.0.0
# No version to be had: refused, saying to start the installed version first.
refused "start the installed version first" "$stop" ""
refused "start the installed version first" "$stop" latest
# No stop file, an empty one, or only a comment: none named.
ok "$work/absent" ""
: > "$work/empty"
ok "$work/empty" ""
printf '# nothing\n' > "$work/comment"
ok "$work/comment" ""
printf 'soon\n' > "$work/bad"
refused "is not a version" "$work/bad" 1.0.0

# The updater's word wins over .env, and only with its lock descriptor.
export EASYRMM_UPDATER_LOCK_FD=3 EASYRMM_UPGRADE_FROM=1.0.0-rc.2
refused "1.0.0-rc.2 runs" "$stop" 1.0.0-rc.9
export EASYRMM_UPGRADE_FROM=1.0.0-rc.5
ok "$stop" ""
# Without the lock descriptor it is not an updater's word.
unset EASYRMM_UPDATER_LOCK_FD
export EASYRMM_UPGRADE_FROM=1.0.0-rc.9
refused "1.0.0-rc.3 runs" "$stop" 1.0.0-rc.3

if [[ $failures -ne 0 ]]; then
  echo "$failures failure(s)" >&2
  exit 1
fi
echo "ok"
