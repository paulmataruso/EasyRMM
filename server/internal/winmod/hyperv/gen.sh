#!/usr/bin/env bash
# Builds <package>/scripts/<action>.ps1 and <package>/pins.go for every package under this folder that has src/*.body
# (ADR-0099, section 2). A script is: hvlib/src/head.txt, then ../hostrun/src/lib.txt (the journal, folder and task helpers
# every module that runs something on the computer shares), then hvlib/src/lib.txt (the helpers every Hyper-V script shares),
# then the package's own src/lib.txt when it has one, then the body. The generated files are what the server embeds and
# pins; edit src/ and run this, and review the pins.go diff: a changed pin is a changed script.
#
# It loops over */src/*.body with no list of scripts, and writes the same bytes for the same input, so a package commits only
# its own scripts/ and pins.go.
#
#   ./gen.sh           write the files
#   ./gen.sh --check   write nothing; fail when a committed file differs from what src/ builds (the CI check)
#
# The AST check follows a tainted value (anything made from $p) by variable name through the whole script, so a helper's local
# that shares a name with a body's variable would be flagged. The shared libraries are therefore written with plain names and
# every variable in them gets an "fn_" prefix here ($p, $_ and $version are kept; so are PowerShell's own variables).
set -euo pipefail
cd "$(dirname "$0")"

mode=write
if [ "${1:-}" = "--check" ]; then mode=check; elif [ -n "${1:-}" ]; then echo "usage: gen.sh [--check]" >&2; exit 2; fi

prefix() {
  python3 -I ../hostrun/prefix.py
}

out="."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [ "$mode" = check ]; then out="$(mktemp -d)"; trap 'rm -rf "$out" "$work"' EXIT; fi

# The runner's text (ops/runner): its own head, hvlib's functions, the runner's functions, one call. It is the same for every package and
# is pinned by its SHA-256 in the task's command. A body whose first line is "# @runner" gets it as constants in front of the body, with its
# package's steps file (<package>/src/steps.psm1, when there is one). ADR-0099 section 1b.5.
# Both texts are gzipped in the script, so it stays under the job's size limit; Expand-HvText gives back the same text, and the SHAs
# are over that plain text.
if [ -f ops/runner/_hvrun.ps1 ]; then
  { cat ops/runner/head.txt; { cat ../hostrun/src/lib.txt; echo; cat hvlib/src/lib.txt; } | prefix; cat ops/runner/mid.txt; echo; cat ops/runner/_hvrun.ps1; cat ops/runner/tail.txt; } > "$work/hvrun.txt"
fi
embed_block() {
  python3 -I -c '
import base64, hashlib, os, struct, sys, zlib
run = open(sys.argv[1], "rb").read()
steps = open(sys.argv[3], "rb").read() if os.path.exists(sys.argv[3]) else b""
# The gzip header and trailer are written here: what gzip.compress writes in the header differs between Python versions.
def pack(b):
    c = zlib.compressobj(9, zlib.DEFLATED, -15)
    z = b"\x1f\x8b\x08\x00\x00\x00\x00\x00\x02\xff" + c.compress(b) + c.flush() + struct.pack("<II", zlib.crc32(b), len(b) & 0xffffffff)
    return base64.b64encode(z).decode()
print("function Expand-HvText([string]$fn_packed) {")
print("    $fn_gz = New-Object System.IO.Compression.GZipStream((New-Object System.IO.MemoryStream(, [Convert]::FromBase64String($fn_packed))), [System.IO.Compression.CompressionMode]::Decompress)")
print("    $fn_out = New-Object System.IO.MemoryStream")
print("    try { $fn_gz.CopyTo($fn_out) } finally { $fn_gz.Dispose() }")
print("    return [System.Text.Encoding]::UTF8.GetString($fn_out.ToArray())")
print("}")
print("$HvRunText = Expand-HvText \x27%s\x27" % pack(run))
print("$HvRunSha = \x27%s\x27" % hashlib.sha256(run).hexdigest())
print("$HvStepsPrefix = \x27%s\x27" % sys.argv[2])
print("$HvStepsText = Expand-HvText \x27%s\x27" % pack(steps))
print("$HvStepsSha = \x27%s\x27" % (hashlib.sha256(steps).hexdigest() if steps else ""))
' "$work/hvrun.txt" "$1" "$2"
}

packages=()
for body in */src/*.body; do
  [ -e "$body" ] || continue
  pkg="${body%%/*}"
  case " ${packages[*]:-} " in *" $pkg "*) ;; *) packages+=("$pkg") ;; esac
done

# A body whose first line is "# @runner <package>" also gets that package's src/lib.txt, and the constants of that package's steps file
# instead of its own: its operation is run by the other package's steps.

# A line "# @include <file>..." among a body's first lines adds those libraries (paths under this folder) after the package's own lib.txt:
# what two packages share without being copied.

# A body whose first line is "# @change" is a hostrun Change client (keep or revert, hostrun/src/change.txt): its script carries
# hostrun's change code and the package's src/external.txt after the libraries, and the change runner as constants in front of the body.
# The runner is the file a SYSTEM task runs to put the change back: the ops runner's head, the same libraries, the package's
# external.txt (which defines Restore-ChangeState and Test-ChangeProbe), the ops runner's two stand-ins for the answer functions, and
# hostrun's tail. It is written to <package>/revert/<package>-revert.txt for review and pinned by its SHA-256 in the scripts that arm it.
# A body without the marker is built exactly as before, so no other script's pin moves.
change_runner() {
  { cat ops/runner/head.txt
    { cat ../hostrun/src/lib.txt; echo; cat ../hostrun/src/change.txt; echo; cat hvlib/src/lib.txt
      if [ -f "$1/src/lib.txt" ]; then echo; cat "$1/src/lib.txt"; fi
      echo; cat "$1/src/external.txt"
    } | prefix
    cat ops/runner/mid.txt; echo; cat ../hostrun/src/runner_tail.txt; }
}
# A body whose first line is "# @task" arms a SYSTEM task of its own: the task's file is the package's lib.txt and src/runner.txt
# behind the ops runner's head, embedded as $TaskRunText and $TaskRunSha and written to <package>/task/<package>-task.txt for review.
task_runner() {
  { cat ops/runner/head.txt
    { cat ../hostrun/src/lib.txt; echo; cat hvlib/src/lib.txt; echo; cat "$1/src/lib.txt"; } | prefix
    cat ops/runner/mid.txt; cat "$1/src/runner.txt"; }
}
task_block() {
  change_block "$1" | sed 's/^\$ChangeRun/$TaskRun/'
}
change_block() {
  python3 -I -c '
import base64, hashlib, sys
run = open(sys.argv[1], "rb").read()
if b"\r" in run:
    sys.exit("the change runner has a carriage return")
print("$ChangeRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\x27%s\x27))" % base64.b64encode(run).decode())
print("$ChangeRunSha = \x27%s\x27" % hashlib.sha256(run).hexdigest())
' "$1"
}

for pkg in "${packages[@]}"; do
  rm -rf "${out:?}/$pkg/scripts.new"
  mkdir -p "$out/$pkg/scripts.new"
  haschange=0
  for body in "$pkg"/src/*.body; do
    if [ "$(head -n 1 "$body")" = "# @change" ]; then
      haschange=1
      [ -f "$pkg/src/external.txt" ] || { echo "gen.sh: $body is a change client but $pkg/src/external.txt is missing" >&2; exit 1; }
    fi
  done
  if [ "$haschange" = 1 ]; then change_runner "$pkg" > "$work/$pkg-change.txt"; fi
  hastask=0
  for body in "$pkg"/src/*.body; do
    if [ "$(head -n 1 "$body")" = "# @task" ]; then hastask=1; fi
  done
  if [ "$hastask" = 1 ]; then task_runner "$pkg" > "$work/$pkg-task.txt"; fi
  for body in "$pkg"/src/*.body; do
    name=$(basename "$body" .body)
    chg=0
    # "# @runner <package>": the operation runs on another package's steps file (and uses its helpers).
    other="$(sed -n '1s/^# @runner \([a-z]*\)$/\1/p' "$body")"
    read -r -a include <<< "$(sed -n '1,3s/^# @include \(.*\)$/\1/p' "$body")"
    for f in "${include[@]}"; do [ -f "$f" ] || { echo "gen.sh: $body includes $f, which is missing" >&2; exit 1; }; done
    if [ "$(head -n 1 "$body")" = "# @change" ]; then chg=1; fi
    { cat hvlib/src/head.txt
      { cat ../hostrun/src/lib.txt; echo
        if [ "$chg" = 1 ]; then cat ../hostrun/src/change.txt; echo; fi
        cat hvlib/src/lib.txt
        if [ -f "$pkg/src/lib.txt" ]; then echo; cat "$pkg/src/lib.txt"; fi
        for f in "${include[@]}"; do echo; cat "$f"; done
        if [ "$chg" = 1 ]; then echo; cat "$pkg/src/external.txt"; fi
        if [ -n "$other" ]; then echo; cat "$other/src/lib.txt"; fi
      } | prefix
      if grep -qx '# @runner' "$body"; then echo; embed_block "$pkg" "$pkg/src/steps.psm1"; fi
      if [ -n "$other" ]; then echo; embed_block "$other" "$other/src/steps.psm1"; fi
      if [ "$chg" = 1 ]; then echo; change_block "$work/$pkg-change.txt"; fi
      if [ "$(head -n 1 "$body")" = "# @task" ]; then echo; task_block "$work/$pkg-task.txt"; fi
      echo; cat "$body"; } > "$out/$pkg/scripts.new/$name.ps1"
  done
  rm -rf "${out:?}/$pkg/revert"
  if [ "$haschange" = 1 ]; then mkdir -p "$out/$pkg/revert"; cp "$work/$pkg-change.txt" "$out/$pkg/revert/$pkg-revert.txt"; fi
  rm -rf "${out:?}/$pkg/task"
  if [ "$hastask" = 1 ]; then mkdir -p "$out/$pkg/task"; cp "$work/$pkg-task.txt" "$out/$pkg/task/$pkg-task.txt"; fi
  rm -rf "${out:?}/$pkg/scripts"
  mv "$out/$pkg/scripts.new" "$out/$pkg/scripts"
  {
    printf 'package %s\n\n// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed\n// script is a changed line.\nvar pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials\n' "$pkg"
    for f in "$out/$pkg"/scripts/*.ps1; do printf '\t"%s": "%s",\n' "$(basename "$f" .ps1)" "$(sha256sum "$f" | cut -d' ' -f1)"; done
    printf '}\n'
  } > "$out/$pkg/pins.go"
  gofmt -w "$out/$pkg/pins.go"
done

if [ "$mode" = check ]; then
  bad=0
  for pkg in "${packages[@]}"; do
    diff -r "$pkg/scripts" "$out/$pkg/scripts" >/dev/null 2>&1 || { echo "gen.sh --check: $pkg/scripts differs from src/; run server/internal/winmod/hyperv/gen.sh" >&2; bad=1; }
    diff "$pkg/pins.go" "$out/$pkg/pins.go" >/dev/null 2>&1 || { echo "gen.sh --check: $pkg/pins.go differs from src/; run server/internal/winmod/hyperv/gen.sh" >&2; bad=1; }
    if [ -d "$pkg/task" ] || [ -d "$out/$pkg/task" ]; then
      diff -r "$pkg/task" "$out/$pkg/task" >/dev/null 2>&1 || { echo "gen.sh --check: $pkg/task differs from src/; run server/internal/winmod/hyperv/gen.sh" >&2; bad=1; }
    fi
    if [ -d "$pkg/revert" ] || [ -d "$out/$pkg/revert" ]; then
      diff -r "$pkg/revert" "$out/$pkg/revert" >/dev/null 2>&1 || { echo "gen.sh --check: $pkg/revert differs from src/; run server/internal/winmod/hyperv/gen.sh" >&2; bad=1; }
    fi
  done
  # A package with scripts/ but no src/ bodies has stale generated files.
  for d in */scripts; do
    [ -d "$d" ] || continue
    pkg="${d%%/*}"
    case " ${packages[*]:-} " in *" $pkg "*) ;; *) echo "gen.sh --check: $d has no src/*.body" >&2; bad=1 ;; esac
  done
  exit "$bad"
fi
