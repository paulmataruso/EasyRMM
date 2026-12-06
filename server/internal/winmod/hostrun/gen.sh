#!/usr/bin/env bash
# Builds testdata/test-revert.txt, the runner file of hostrun's own test module (scripts/ci/test-hostrun.ps1): a runner is what a
# module's gen.sh makes for a keep-or-revert change, namely src/runner_head.txt, then src/lib.txt and src/change.txt with their
# variables prefixed (prefix.py), then the module's restore functions, then src/runner_tail.txt. A module's gen.sh does the same
# with its own restore functions and pins the result.
#
#   ./gen.sh           write the file
#   ./gen.sh --check   write nothing; fail when the committed file differs from what src/ builds (the CI check)
set -euo pipefail
cd "$(dirname "$0")"

mode=write
if [ "${1:-}" = "--check" ]; then mode=check; elif [ -n "${1:-}" ]; then echo "usage: gen.sh [--check]" >&2; exit 2; fi

out="$(mktemp)"
trap 'rm -f "$out"' EXIT
{
  cat src/runner_head.txt
  { cat src/lib.txt; echo; cat src/change.txt; } | python3 -I prefix.py
  echo
  cat testdata/restore-test.txt
  cat src/runner_tail.txt
} > "$out"

if [ "$mode" = check ]; then
  diff -q testdata/test-revert.txt "$out" >/dev/null 2>&1 || { echo "gen.sh --check: testdata/test-revert.txt differs from src/; run server/internal/winmod/hostrun/gen.sh" >&2; exit 1; }
else
  cp "$out" testdata/test-revert.txt
fi
