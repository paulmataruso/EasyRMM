#!/bin/sh
# Builds the EasyRMM agent's DEBs with dpkg-deb (not nfpm) from agents.sh's
# Linux builds, the very files the server image carries (ADR-0056):
#
#   scripts/release/deb.sh <version> <agents-dir> <out-dir>
#
# writes easyrmm-agent_<deb version>_{amd64,arm64}.deb. <version> is what
# agents.sh took (v1.2.3, v1.2.3-rc.1, an edge version, a "git describe", or
# dev); the DEB's is 1.2.3, 1.2.3~rc.1, 1.2.3+4.gabc or 0.0.0~dev. The
# output depends only on its inputs: SOURCE_DATE_EPOCH (default: the
# commit's date) clamps every date. Needs dpkg-deb.
set -eu

[ $# -eq 3 ] || { echo "usage: deb.sh <version> <agents-dir> <out-dir>" >&2; exit 2; }
version=$1 agents=$2 out=$3
root=$(cd "$(dirname "$0")/../.." && pwd)
src=$root/scripts/release/deb
epoch=${SOURCE_DATE_EPOCH:-$(git -C "$root" log -1 --format=%ct 2> /dev/null || echo 0)}
export SOURCE_DATE_EPOCH="$epoch"
umask 022

# debversion prints the Debian version of a release version.
debversion() {
  v=${1#v}
  case $v in
  dev) echo "0.0.0~dev" ;;
  '' | *[!0-9A-Za-z.+~-]*) echo "deb: \"$1\" is not a version" >&2; return 1 ;;
  *-rc.* | *-edge.*) echo "$v" | sed 's/-/~/' ;;
  *-*) echo "$v" | sed 's/-/+/; s/-/./g' ;;
  [!0-9]*) echo "0.0.0+$v" ;;
  *) echo "$v" ;;
  esac
}
dver=$(debversion "$version")
mkdir -p "$out"
out=$(cd "$out" && pwd)
agents=$(cd "$agents" && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

for arch in amd64 arm64; do
  bin=$agents/easyrmm-agent-linux-$arch
  [ -f "$bin" ] || { echo "deb: no $bin" >&2; exit 1; }
  pkg=$work/$arch
  install -d -m 0755 "$pkg/DEBIAN" "$pkg/usr/libexec/easyrmm-agent" "$pkg/usr/sbin" "$pkg/usr/share/doc/easyrmm-agent"
  install -d -m 0700 "$pkg/etc/easyrmm-agent"
  install -m 0755 "$bin" "$pkg/usr/libexec/easyrmm-agent/easyrmm-agent"
  ln -s ../libexec/easyrmm-agent/easyrmm-agent "$pkg/usr/sbin/easyrmm-agent"
  install -m 0644 "$root/LICENSE.md" "$pkg/usr/share/doc/easyrmm-agent/copyright"
  for s in postinst prerm postrm; do install -m 0755 "$src/$s" "$pkg/DEBIAN/$s"; done
  size=$(( ($(wc -c < "$bin") + 1023) / 1024 ))
  sed "s/@VERSION@/$dver/; s/@ARCH@/$arch/; s/@SIZE@/$size/" "$src/control.in" > "$pkg/DEBIAN/control"
  chmod 0644 "$pkg/DEBIAN/control"
  find "$pkg" -exec touch -h -d "@$epoch" {} +
  dpkg-deb --root-owner-group -Zxz -z6 --build "$pkg" "$out/easyrmm-agent_${dver}_$arch.deb" > /dev/null
  echo "deb: easyrmm-agent_${dver}_$arch.deb"
done
