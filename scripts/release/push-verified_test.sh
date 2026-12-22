#!/bin/sh
# Tests for push-verified.sh, with oras and sleep stubbed:
#
#   scripts/release/push-verified_test.sh
#
# The stub's cp fails CP_FAILS times. A tag resolves once STORED_AT copies
# were tried, to RESOLVES; the tag named by OTHER_TAG is another digest.
set -eu

script=$(cd "$(dirname "$0")" && pwd)/push-verified.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"

cat > "$work/bin/oras" <<'STUB'
#!/bin/sh
case $1 in
  cp)
    n=$(($(cat "$STATE/cp") + 1)); echo "$n" > "$STATE/cp"
    [ "$n" -gt "$CP_FAILS" ] || { echo "Error response from registry: sha256:abc: not found" >&2; exit 1; } ;;
  resolve)
    [ "$(cat "$STATE/cp")" -ge "$STORED_AT" ] || { echo "Error: $2: not found" >&2; exit 1; }
    if [ "${2##*:}" = "$OTHER_TAG" ]; then echo sha256:other; else echo "$RESOLVES"; fi ;;
  *) echo "oras stub: unexpected $*" >&2; exit 3 ;;
esac
STUB
# shellcheck disable=SC2016 # the stub expands these, not this script.
printf '#!/bin/sh\necho "$1" >> "$STATE/slept"\n' > "$work/bin/sleep"
chmod +x "$work/bin/oras" "$work/bin/sleep"

failures=0
# check <name> <exit> <copies> <cp fails> <stored at> <resolves> [other tag]
check() {
  echo 0 > "$work/cp"
  : > "$work/slept"
  status=0
  PATH="$work/bin:$PATH" STATE=$work CP_FAILS=$4 STORED_AT=$5 RESOLVES=$6 OTHER_TAG=${7-} \
    "$script" layout sha256:good registry/image 1.2.3 1.2 latest > "$work/out" 2>&1 || status=$?
  if [ "$status" = "$2" ] && [ "$(cat "$work/cp")" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: exit $status after $(cat "$work/cp") copies, want $2 after $3"
    sed 's/^/     /' "$work/out"
    failures=$((failures + 1))
  fi
}

check "pushed first time"                      0 1 0 1 sha256:good
check "fails twice, then succeeds"             0 3 2 3 sha256:good
check "fails, but the tags are the digest"     0 1 9 1 sha256:good
check "succeeds, tags visible a try later"     0 2 0 2 sha256:good
check "never stored"                           1 4 9 9 sha256:good
[ "$(tr '\n' ' ' < "$work/slept")" = "10 20 40 " ] || { echo "FAIL backoff: $(cat "$work/slept")"; failures=$((failures + 1)); }
check "fails, version tag is another digest"   1 1 9 1 sha256:wrong
check "succeeds, version tag another digest"   1 1 0 1 sha256:wrong
check "latest stays another digest"            1 4 0 1 sha256:good latest
check "fails, latest stays another digest"     1 4 9 1 sha256:good latest

[ "$failures" = 0 ] || exit 1
