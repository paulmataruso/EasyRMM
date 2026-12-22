#!/bin/bash
# Pushes a checked OCI layout under its tags and returns 0 only once every
# tag resolves to the checked digest:
#
#   scripts/release/push-verified.sh <layout> <digest> <repository> <tag>...
#
# GHCR can answer "not found" after a write that succeeded (read-after-write
# lag), so a failed oras cp is not taken at its word: the registry is asked
# what each tag is, and the copy, which skips what exists, is run again, up to
# four times in all. The first tag is the version's: if it is ever another
# digest, nothing more is pushed. The caller has found it unpublished.
set -euo pipefail

[ $# -ge 4 ] || { echo "usage: push-verified.sh <layout> <digest> <repository> <tag>..." >&2; exit 2; }
layout=$1 digest=$2 repo=$3
shift 3
tags=("$@")

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

delays=(10 20 40)
attempts=$((${#delays[@]} + 1))
for ((attempt = 1; attempt <= attempts; attempt++)); do
  status=0
  oras cp --from-oci-layout "$layout@$digest" "$repo:$(IFS=,; echo "${tags[*]}")" 2> "$work/cp.err" || status=$?
  cat "$work/cp.err" >&2

  matched=0 found=()
  for tag in "${tags[@]}"; do
    if got=$(oras resolve "$repo:$tag" 2> "$work/resolve.err"); then
      found+=("$repo:$tag is $got")
      if [ "$got" = "$digest" ]; then
        matched=$((matched + 1))
      elif [ "$tag" = "${tags[0]}" ]; then
        echo "::error::$repo:$tag is $got, not the checked $digest: nothing more is pushed"
        exit 1
      fi
    else
      found+=("$repo:$tag does not resolve: $(tr '\n' ' ' < "$work/resolve.err")")
    fi
  done
  if [ "$matched" -eq "${#tags[@]}" ]; then
    [ "$status" -eq 0 ] || echo "::notice::oras cp failed, yet every tag is $digest: the push is done."
    exit 0
  fi

  echo "Attempt $attempt of $attempts: oras cp exited $status."
  printf '  %s\n' "${found[@]}"
  if ((attempt < attempts)); then sleep "${delays[attempt - 1]}"; fi
done

echo "::error::$repo was not pushed as $digest after $attempts attempts; oras cp exited $status: $(tr '\n' ' ' < "$work/cp.err")"
for line in "${found[@]}"; do echo "::error::$line"; done
exit 1
