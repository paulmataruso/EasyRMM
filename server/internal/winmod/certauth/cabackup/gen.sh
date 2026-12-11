#!/usr/bin/env bash
# Builds scripts/<action>.ps1, pins.go and the runner's text files for the CA backup module (ADR-0103, package C1) from src/.
#
# A script is: src/head.txt, then the fragments src/uses.txt lists for it, put together after hostrun's library (the journal,
# folder, file and task helpers every module that runs something on the computer shares) and run through ../../hostrun/prefix.py (every
# variable of a library gets an "fn_" prefix, so the AST check's taint follow cannot meet a helper's local; $p, $_ and $version are
# kept), then src/<action>.body. A body whose first line is "# @runner" also gets the restore runner as constants in front of it.
#
# The restore runner (the file a SYSTEM scheduled task runs, root CA) is: hostrun's runner head, then the same libraries prefixed
# (hostrun lib, lib.txt, journal.txt, steps.txt), then runner/tail.txt. It is pinned by its SHA-256, which the restore script writes in the
# task's command. testdata/ca-restore-runner.txt is that text; testdata/ca-restore-gate.txt is it with one function redefined
# (testdata/gate.txt) so that a test can stop it after the CA service was stopped. Neither is embedded in a script but the first.
#
#   ./gen.sh           write the files
#   ./gen.sh --check   write nothing; fail when a committed file differs from what src/ builds (the CI check)
set -euo pipefail
cd "$(dirname "$0")"

mode=write
if [ "${1:-}" = "--check" ]; then mode=check; elif [ -n "${1:-}" ]; then echo "usage: gen.sh [--check]" >&2; exit 2; fi

hostrun=../../hostrun
prefix() { python3 -I "$hostrun/prefix.py"; }

out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/scripts" "$out/testdata"

# The runner's text.
{ cat "$hostrun/src/runner_head.txt"
  { cat "$hostrun/src/lib.txt"; echo; cat src/lib.txt; echo; cat src/journal.txt; echo; cat src/steps.txt; } | prefix
  echo; cat runner/tail.txt; } > "$out/testdata/ca-restore-runner.txt"
{ cat "$hostrun/src/runner_head.txt"
  { cat "$hostrun/src/lib.txt"; echo; cat src/lib.txt; echo; cat src/journal.txt; echo; cat src/steps.txt; } | prefix
  echo; cat testdata/gate.txt; echo; cat runner/tail.txt; } > "$out/testdata/ca-restore-gate.txt"

embed_block() {
  python3 -I -c '
import base64, hashlib, sys
run = open(sys.argv[1], "rb").read()
print("$CaRunText = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String(\x27%s\x27))" % base64.b64encode(run).decode())
print("$CaRunSha = \x27%s\x27" % hashlib.sha256(run).hexdigest())
' "$1"
}

for body in src/*.body; do
  name=$(basename "$body" .body)
  uses=$(grep -E "^${name}:" src/uses.txt | head -n1 | cut -d: -f2)
  [ -n "$uses" ] || { echo "gen.sh: src/uses.txt has no line for $name" >&2; exit 1; }
  { cat src/head.txt
    { cat "$hostrun/src/lib.txt"
      for f in $uses; do echo; cat "src/$f.txt"; done
    } | prefix
    if grep -qx '# @runner' "$body"; then echo; embed_block "$out/testdata/ca-restore-runner.txt"; fi
    echo; cat "$body"; } > "$out/scripts/$name.ps1"
done
{
  printf 'package cabackup\n\n// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed\n// script is a changed line.\nvar pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials\n'
  for f in "$out"/scripts/*.ps1; do printf '\t"%s": "%s",\n' "$(basename "$f" .ps1)" "$(sha256sum "$f" | cut -d' ' -f1)"; done
  printf '}\n'
} > "$out/pins.go"
gofmt -w "$out/pins.go"

if [ "$mode" = check ]; then
  bad=0
  diff -r scripts "$out/scripts" >/dev/null 2>&1 || { echo "gen.sh --check: scripts/ differs from src/; run server/internal/winmod/certauth/cabackup/gen.sh" >&2; bad=1; }
  diff pins.go "$out/pins.go" >/dev/null 2>&1 || { echo "gen.sh --check: pins.go differs from src/; run server/internal/winmod/certauth/cabackup/gen.sh" >&2; bad=1; }
  for f in ca-restore-runner.txt ca-restore-gate.txt; do
    diff "testdata/$f" "$out/testdata/$f" >/dev/null 2>&1 || { echo "gen.sh --check: testdata/$f differs from src/; run server/internal/winmod/certauth/cabackup/gen.sh" >&2; bad=1; }
  done
  exit "$bad"
fi
rm -rf scripts
mv "$out/scripts" scripts
cp "$out/pins.go" pins.go
cp "$out/testdata/ca-restore-runner.txt" "$out/testdata/ca-restore-gate.txt" testdata/
