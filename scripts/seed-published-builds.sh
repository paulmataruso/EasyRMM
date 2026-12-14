#!/usr/bin/env bash
# Prints INSERT statements for published_agent_builds from the SHA256SUMS of
# every published easyrmm-v* release of the project, the raw agent binaries
# only (the recovery copy is the raw binary). Releases without SHA256SUMS are
# listed on stderr. Use it to seed a migration when a release must add rows:
#   scripts/seed-published-builds.sh [repo] > rows.sql
set -euo pipefail
repo="${1:-paulmataruso/EasyRMM}"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
tags="$(gh release list -R "$repo" --limit 200 --json tagName -q '.[].tagName' | grep '^easyrmm-v' | sort -V)"
for tag in $tags; do
  d="$work/$tag"
  mkdir -p "$d"
  if ! gh release download "$tag" -R "$repo" -p SHA256SUMS -D "$d" >/dev/null 2>&1; then
    echo "skipped $tag: no SHA256SUMS" >&2
    continue
  fi
  version="${tag#easyrmm-v}"
  while read -r sha file; do
    file="${file#\*}"
    case "$file" in
      easyrmm-agent-linux-386) os=linux arch=386 ;;
      easyrmm-agent-linux-amd64) os=linux arch=amd64 ;;
      easyrmm-agent-linux-arm) os=linux arch=arm ;;
      easyrmm-agent-linux-arm64) os=linux arch=arm64 ;;
      easyrmm-agent-windows-amd64.exe) os=windows arch=amd64 ;;
      easyrmm-agent-windows-arm64.exe) os=windows arch=arm64 ;;
      *) continue ;;
    esac
    printf "    ('%s', '%s', '%s', '%s', true),\n" "$os" "$arch" "$sha" "$version"
  done <"$d/SHA256SUMS"
done
