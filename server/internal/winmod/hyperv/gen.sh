#!/usr/bin/env bash
# Builds <package>/scripts/<action>.ps1 and <package>/pins.go for every package under this folder that has src/*.body
# (ADR-0099, section 2). A script is: hvlib/src/head.txt, then hvlib/src/lib.txt (the helpers every Hyper-V script shares),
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
  python3 -I -c '
import re, sys
# PowerShell'"'"'s automatic and preference variables are never renamed: $fn_LASTEXITCODE is a variable nobody sets.
keep = {"p", "_", "version", "true", "false", "null", "ErrorActionPreference", "LASTEXITCODE", "env", "PSScriptRoot", "args", "input", "Error", "Matches", "PSItem", "MyInvocation", "PSVersionTable", "HOME", "PID", "Host", "PWD", "PSBoundParameters", "this", "ExecutionContext", "StackTrace", "ProgressPreference", "WarningPreference", "VerbosePreference", "InformationPreference", "ConfirmPreference", "OFS", "IsWindows", "PSCmdlet", "foreach", "switch", "PSCommandPath", "ShellId", "NestedPromptLevel"}
def sub(m):
    return m.group(0) if m.group(1) in keep else "$fn_" + m.group(1)
sys.stdout.write(re.sub(r"\$([A-Za-z_][A-Za-z0-9_]*)", sub, re.sub(r"@([A-Za-z_][A-Za-z0-9_]*)", lambda m: "@fn_" + m.group(1), sys.stdin.read())))
'
}

out="."
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
if [ "$mode" = check ]; then out="$(mktemp -d)"; trap 'rm -rf "$out" "$work"' EXIT; fi

# The runner's text (ops/runner): its own head, hvlib's functions, the runner's functions, one call. It is the same for every package and
# is pinned by its SHA-256 in the task's command. A body whose first line is "# @runner" gets it as constants in front of the body, with its
# package's steps file (<package>/src/steps.psm1, when there is one). ADR-0099 section 1b.5.
if [ -f ops/runner/_hvrun.ps1 ]; then
  { cat ops/runner/head.txt; prefix < hvlib/src/lib.txt; cat ops/runner/mid.txt; echo; cat ops/runner/_hvrun.ps1; cat ops/runner/tail.txt; } > "$work/hvrun.txt"
fi
embed_block() {
  python3 -I -c '
import base64, hashlib, os, sys
run = open(sys.argv[1], "rb").read()
steps = open(sys.argv[3], "rb").read() if os.path.exists(sys.argv[3]) else b""
def b64(b):
    return base64.b64encode(b).decode()
print("$HvRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\x27%s\x27))" % b64(run))
print("$HvRunSha = \x27%s\x27" % hashlib.sha256(run).hexdigest())
print("$HvStepsPrefix = \x27%s\x27" % sys.argv[2])
print("$HvStepsText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\x27%s\x27))" % b64(steps))
print("$HvStepsSha = \x27%s\x27" % (hashlib.sha256(steps).hexdigest() if steps else ""))
' "$work/hvrun.txt" "$1" "$2"
}

packages=()
for body in */src/*.body; do
  [ -e "$body" ] || continue
  pkg="${body%%/*}"
  case " ${packages[*]:-} " in *" $pkg "*) ;; *) packages+=("$pkg") ;; esac
done

for pkg in "${packages[@]}"; do
  rm -rf "${out:?}/$pkg/scripts.new"
  mkdir -p "$out/$pkg/scripts.new"
  for body in "$pkg"/src/*.body; do
    name=$(basename "$body" .body)
    { cat hvlib/src/head.txt
      { cat hvlib/src/lib.txt
        if [ -f "$pkg/src/lib.txt" ]; then echo; cat "$pkg/src/lib.txt"; fi
      } | prefix
      if grep -qx '# @runner' "$body"; then echo; embed_block "$pkg" "$pkg/src/steps.psm1"; fi
      echo; cat "$body"; } > "$out/$pkg/scripts.new/$name.ps1"
  done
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
  done
  # A package with scripts/ but no src/ bodies has stale generated files.
  for d in */scripts; do
    [ -d "$d" ] || continue
    pkg="${d%%/*}"
    case " ${packages[*]:-} " in *" $pkg "*) ;; *) echo "gen.sh --check: $d has no src/*.body" >&2; bad=1 ;; esac
  done
  exit "$bad"
fi
