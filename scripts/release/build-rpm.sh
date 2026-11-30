#!/bin/sh
# Builds the agent RPMs (ADR-0056) with rpmbuild, in a pinned container with networking off.
#
#   scripts/release/build-rpm.sh <version> <agents-dir> <out-dir>
#
# <agents-dir> holds easyrmm-agent-linux-{amd64,arm64} (scripts/release/agents.sh, make build-agents).
# Writes <out-dir>/easyrmm-agent-<rpm-version>-1.{x86_64,aarch64}.rpm, each with a .sha256. The RPM carries the
# agent byte for byte. The RPMs are UNSIGNED: signing hooks in after this script, on the finished files, with
# `rpmsign --addsign` from the same container image, only on a tag build in the protected `release` environment
# (ADR-0056, key decision pending). Edge builds are never signed.
set -eu

[ $# -eq 3 ] || { echo "usage: build-rpm.sh <version> <agents-dir> <out-dir>" >&2; exit 2; }
root=$(cd "$(dirname "$0")/../.." && pwd)
agents=$(cd "$2" && pwd)
mkdir -p "$3"
out=$(cd "$3" && pwd)
version=$("$root/scripts/release/rpm-version.sh" "$1")
image=easyrmm-rpm-builder:rpm6.0.1

docker build -q -t "$image" "$root/packaging/rpm" >/dev/null

for pair in amd64:x86_64 arm64:aarch64; do
  goarch=${pair%%:*} rpmarch=${pair##*:}
  [ -f "$agents/easyrmm-agent-linux-$goarch" ] || { echo "missing $agents/easyrmm-agent-linux-$goarch" >&2; exit 1; }
  rpm="easyrmm-agent-$version-1.$rpmarch.rpm"
  rm -f "$out/$rpm" "$out/$rpm.sha256"
  docker run --rm --network none \
    -v "$root/packaging/rpm:/pkg:ro" \
    -v "$agents/easyrmm-agent-linux-$goarch:/agent/easyrmm-agent:ro" \
    -v "$root/LICENSE.md:/agent/LICENSE.md:ro" \
    -v "$out:/out" \
    "$image" sh -euc '
      version="$1"; rpmarch="$2"; rpm="$3"
      mkdir -p /tmp/src && cp /agent/easyrmm-agent /agent/LICENSE.md /tmp/src/
      rpmbuild -bb --quiet --target "$rpmarch" \
        --define "_topdir /tmp/rpmbuild" --define "er_version $version" --define "er_source /tmp/src" \
        /pkg/easyrmm-agent.spec >/dev/null
      cp "/tmp/rpmbuild/RPMS/$rpmarch/easyrmm-agent-$version-1.$rpmarch.rpm" "/out/$rpm"
      rpm -qp --qf "%{NAME} %{VERSION} %{ARCH}\n" "/out/$rpm" | grep -q "^easyrmm-agent $version $rpmarch$"
      want=$(sha256sum /agent/easyrmm-agent | cut -d" " -f1)
      rpm2cpio "/out/$rpm" > /tmp/payload.cpio
      (cd /tmp && cpio -id --quiet ./usr/libexec/easyrmm-agent/easyrmm-agent < /tmp/payload.cpio)
      sha256sum /tmp/usr/libexec/easyrmm-agent/easyrmm-agent | grep -q "^$want "
      chown "$(stat -c %u:%g /out)" "/out/$rpm"' sh "$version" "$rpmarch" "$rpm"
  hash=$(sha256sum "$out/$rpm" | cut -d' ' -f1)
  printf '%s  %s\n' "$hash" "$rpm" > "$out/$rpm.sha256"
  echo "$out/$rpm"
done
