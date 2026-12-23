#!/usr/bin/env bash
# Installs packages from the distribution's archive on a hosted Ubuntu runner:
# scripts/ci/apt-install.sh PACKAGE...
#
# Three tries. A mirror that crawls or hangs fails a try in five minutes instead
# of eating the job's hours, and a try that was killed part way leaves dpkg
# interrupted, which is finished before the next one. The runner images carry
# Microsoft's package archive, which nothing here installs from and which now
# and then answers 403, failing apt-get update as a whole; it is taken out.
set -u

sources=${APT_SOURCES_DIR:-/etc/apt/sources.list.d}
grep -lr 'packages\.microsoft\.com' "$sources" 2>/dev/null | while IFS= read -r f; do
  sudo rm -f -- "$f"
done

for attempt in 1 2 3; do
  if sudo DEBIAN_FRONTEND=noninteractive timeout 300 dpkg --configure -a &&
    sudo timeout 300 apt-get -o Acquire::Retries=3 update &&
    sudo DEBIAN_FRONTEND=noninteractive timeout 600 apt-get -o Acquire::Retries=3 install -y --no-install-recommends "$@"; then
    exit 0
  fi
  echo "attempt $attempt of installing $* failed" >&2
done
exit 1
