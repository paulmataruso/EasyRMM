#!/usr/bin/env bash
# Vendors the data files of ChrisTitusTech/winutil (MIT) at one release tag into
# server/internal/winutil/upstream/ (ADR-0109). Nothing here runs upstream code and
# nothing is fetched when EasyRMM runs: the files are read once, hashed, and
# committed, and a person reads the diff of the pull request this makes.
#
# usage: scripts/winutil-sync.sh [tag]     (no tag: the latest release)
# env:   GITHUB_TOKEN (optional, raises the API limit), UPSTREAM_REPO (tests)
set -euo pipefail

repo="${UPSTREAM_REPO:-ChrisTitusTech/winutil}"
root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
dest="$root/server/internal/winutil/upstream"
files=(tweaks.json feature.json applications.json appx.json dns.json preset.json)

api() {
  local auth=()
  if [ -n "${GITHUB_TOKEN:-}" ]; then auth=(-H "Authorization: Bearer $GITHUB_TOKEN"); fi
  curl -fsSL "${auth[@]}" -H "Accept: application/vnd.github+json" "https://api.github.com/repos/$repo/$1"
}

tag="${1:-}"
if [ -z "$tag" ]; then
  tag="$(api releases/latest | jq -r .tag_name)"
fi
[[ "$tag" =~ ^[0-9]{2}\.[0-9]{2}\.[0-9]{2}$ ]] || { echo "unexpected release tag: $tag" >&2; exit 1; }

release="$(api "releases/tags/$tag")"
digest="$(jq -r '[.assets[] | select(.name == "winutil.ps1")][0].digest // empty' <<<"$release")"
digest="${digest#sha256:}"
[[ "$digest" =~ ^[0-9a-f]{64}$ ]] || { echo "the release has no winutil.ps1 digest" >&2; exit 1; }
sha="$(api "commits/$tag" | jq -r .sha)"
[[ "$sha" =~ ^[0-9a-f]{40}$ ]] || { echo "could not resolve the tag to a commit" >&2; exit 1; }

raw() { curl -fsSL "https://raw.githubusercontent.com/$repo/$sha/$1"; }

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/$tag"
for f in "${files[@]}"; do
  raw "config/$f" >"$work/$tag/$f"
  # Upstream writes raw line breaks inside strings (PowerShell reads them); the Go loader and its tests are the validator.
  [ -s "$work/$tag/$f" ] || { echo "empty file: $f" >&2; exit 1; }
done
raw LICENSE >"$work/$tag/LICENSE"

hashes="$(cd "$work/$tag" && for f in "${files[@]}" LICENSE; do printf '%s %s\n' "$f" "$(sha256sum "$f" | cut -d' ' -f1)"; done |
  jq -Rn '[inputs | split(" ") | {key: .[0], value: .[1]}] | from_entries')"
jq -n --arg tag "$tag" --arg sha "$sha" --arg release "$digest" --arg repo "$repo" --argjson files "$hashes" \
  '{repo: $repo, tag: $tag, commit: $sha, releaseSha256: $release, files: $files}' >"$work/UPSTREAM.json"

# Replace the old tag's directory; the diff is empty when nothing changed.
mkdir -p "$dest"
find "$dest" -mindepth 1 -maxdepth 1 -type d -exec rm -rf {} +
cp -r "$work/$tag" "$dest/$tag"
cp "$work/UPSTREAM.json" "$dest/UPSTREAM.json"
echo "vendored $repo $tag ($sha)"
