# shellcheck shell=bash
# The required upgrade stop of setup.sh --upgrade (ADR-0052, "Required
# upgrade stops"), sourced by it. A release's bundle names, in
# deploy/upgrade-from, the version a deployment must already run before it
# installs this one. setup.sh --upgrade refuses the jump, in words like the
# updater's, before it changes anything.
#
# Versions are written as the updater reads them (1.2.3, 1.2.3-rc.4,
# 1.2.3-rc.4.edge.412.1, 1.2.4-edge.415.1), with or without a leading v.

# version_cmp prints -1, 0 or 1: how the version $1 sorts against $2, by the
# rules of semantic versioning, as the updater orders them: a pre-release
# sorts before its release, numbers compare as numbers and sort before words,
# and a longer pre-release sorts after a shorter one it starts with.
version_cmp() {
  local a=${1#v} b=${2#v} pa="" pb="" i x y
  local -a na nb ia ib
  [[ "$a" != *-* ]] || pa=${a#*-}
  [[ "$b" != *-* ]] || pb=${b#*-}
  IFS=. read -ra na <<< "${a%%-*}"
  IFS=. read -ra nb <<< "${b%%-*}"
  for i in 0 1 2; do
    x=${na[$i]:-0} y=${nb[$i]:-0}
    if ((10#$x < 10#$y)); then echo -1; return; fi
    if ((10#$x > 10#$y)); then echo 1; return; fi
  done
  if [[ -z "$pa" && -z "$pb" ]]; then echo 0; return; fi
  if [[ -z "$pa" ]]; then echo 1; return; fi
  if [[ -z "$pb" ]]; then echo -1; return; fi
  IFS=. read -ra ia <<< "$pa"
  IFS=. read -ra ib <<< "$pb"
  for ((i = 0; i < ${#ia[@]} && i < ${#ib[@]}; i++)); do
    x=${ia[$i]} y=${ib[$i]}
    if [[ "$x" =~ ^[0-9]+$ && "$y" =~ ^[0-9]+$ ]]; then
      if ((10#$x < 10#$y)); then echo -1; return; fi
      if ((10#$x > 10#$y)); then echo 1; return; fi
    elif [[ "$x" =~ ^[0-9]+$ ]]; then
      echo -1; return
    elif [[ "$y" =~ ^[0-9]+$ ]]; then
      echo 1; return
    elif [[ "$x" < "$y" ]]; then
      echo -1; return
    elif [[ "$x" > "$y" ]]; then
      echo 1; return
    fi
  done
  if ((${#ia[@]} < ${#ib[@]})); then echo -1; elif ((${#ia[@]} > ${#ib[@]})); then echo 1; else echo 0; fi
}

# version_ok reports whether $1 is a version the updater installs.
version_ok() {
  [[ "$1" =~ ^v?(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})\.(0|[1-9][0-9]{0,8})(-(rc\.[1-9][0-9]{0,8}(\.edge\.[1-9][0-9]{0,8}\.[1-9][0-9]{0,8})?|edge\.[1-9][0-9]{0,8}\.[1-9][0-9]{0,8}))?$ ]]
}

# installed_version prints the version that runs now, or nothing. In this
# order: the version the updater read at its step 1 and passes in
# EASYRMM_UPGRADE_FROM (it runs setup.sh with the services stopped, and with
# its lock descriptor), the running server's own word, and, with the server
# stopped, the old .env's EASYRMM_VERSION, read before setup.sh rewrites it
# ($1 is the .env's value).
installed_version() {
  local v=""
  if [[ -n "${EASYRMM_UPDATER_LOCK_FD:-}" && -n "${EASYRMM_UPGRADE_FROM:-}" ]]; then
    v=$EASYRMM_UPGRADE_FROM
  else
    v=$(docker compose exec -T server easyrmm-server version 2> /dev/null | tr -d '\r' | head -n 1 || true)
    [[ -n "$v" ]] || v=${1%%@*}
  fi
  v=${v#v}
  if version_ok "$v"; then echo "$v"; fi
}

# check_upgrade_stop dies when the deployment runs a version below the stop
# the bundle names ($1: the stop file; $2: the old .env's EASYRMM_VERSION). A
# bundle with no stop file, or an empty one, names none.
check_upgrade_stop() {
  local file=$1 stop installed
  [[ -f "$file" ]] || return 0
  stop=$(sed -e 's/#.*//' -e 's/[[:space:]]//g' "$file" | grep -m1 . || true)
  [[ -n "$stop" ]] || return 0
  version_ok "$stop" || die "$file names $stop, which is not a version"
  installed=$(installed_version "${2:-}")
  [[ -n "$installed" ]] ||
    die "this release installs only over ${stop#v} or later, and no running version could be learned (the server is stopped and .env's EASYRMM_VERSION names none): start the installed version first, then run --upgrade again"
  if [[ "$(version_cmp "$installed" "$stop")" == -1 ]]; then
    die "this release installs only over ${stop#v} or later, and ${installed} runs: install ${stop#v} first (docs/operations/upgrading.md)"
  fi
}
