#!/usr/bin/env bash
# Writes the Go and TypeScript copies of the Hyper-V access contract from contract.json (ADR-0104):
#   internal/hvaccess/contract_gen.go
#   web/src/pages/devices/modules/hyperv/access/contract.gen.ts
#   web/src/pages/devices/modules/hyperv/access/native.gen.ts   (ADR-0107)
#   web/src/pages/devices/modules/hyperv/access/refusals.ts
#
#   ./gen.sh           write the files
#   ./gen.sh --check   write nothing; fail when a committed file differs from what contract.json builds (the CI check)
set -euo pipefail
cd "$(dirname "$0")"

mode=write
if [ "${1:-}" = "--check" ]; then mode=check; elif [ -n "${1:-}" ]; then echo "usage: gen.sh [--check]" >&2; exit 2; fi

web="../../web/src/pages/devices/modules/hyperv/access"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

python3 -I gen.py "$work"
gofmt -w "$work/contract_gen.go"

bad=0
place() { # <generated name> <destination>
  if [ "$mode" = check ]; then
    if ! cmp -s "$work/$1" "$2"; then echo "stale: $2 differs from contract.json; run internal/hvaccess/gen.sh" >&2; bad=1; fi
  else
    mkdir -p "$(dirname "$2")"
    cp "$work/$1" "$2"
  fi
}
place contract_gen.go contract_gen.go
place contract.gen.ts "$web/contract.gen.ts"
place native.gen.ts "$web/native.gen.ts"
place refusals.ts "$web/refusals.ts"
exit "$bad"
