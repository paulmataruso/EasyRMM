#!/usr/bin/env bash
# Builds scripts/<action>.ps1 from src/: head + lib + the action's body. The generated files are what the server embeds
# and pins; edit src/ and run this, which also rewrites the hashes in pins.go (review that diff: a changed pin is a
# changed script).
set -euo pipefail
cd "$(dirname "$0")"
mkdir -p scripts
for body in src/*.body; do
  name=$(basename "$body" .body)
  { cat src/head.txt src/lib.txt; echo; cat "$body"; } > "scripts/$name.ps1"
done
{
  printf 'package nps\n\n// pins are the SHA-256 of each embedded script, written by gen.sh and reviewed with the script: a changed\n// script is a changed line.\nvar pins = map[string]string{ //nolint:gosec // SHA-256 of scripts, not credentials\n'
  for f in scripts/*.ps1; do printf '\t"%s": "%s",\n' "$(basename "$f" .ps1)" "$(sha256sum "$f" | cut -d' ' -f1)"; done
  printf '}\n'
} > pins.go
gofmt -w pins.go
