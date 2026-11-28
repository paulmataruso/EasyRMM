#!/bin/sh
# Checks the DEBs deb.sh built (ADR-0056, one build): each carries the
# release's agent for its architecture, byte for byte, with the files, modes,
# scripts and fields the package is meant to have.
#
#   scripts/release/check-debs.sh <dir holding easyrmm-agent_*.deb and the agents>
#
# Needs dpkg-deb.
set -eu

die() { echo "check-debs: $*" >&2; exit 1; }
[ $# -eq 1 ] || die "usage: check-debs.sh <dir>"
dir=$1
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
n=0
for arch in amd64 arm64; do
  set -- "$dir"/easyrmm-agent_*_"$arch".deb
  [ $# -eq 1 ] && [ -f "$1" ] || die "want one DEB for $arch in $dir"
  deb=$1
  x=$work/$arch
  dpkg-deb -x "$deb" "$x"
  dpkg-deb -e "$deb" "$work/$arch.ctl"
  want=$(sha256sum < "$dir/easyrmm-agent-linux-$arch")
  got=$(sha256sum < "$x/usr/libexec/easyrmm-agent/easyrmm-agent")
  [ "$want" = "$got" ] || die "$deb does not carry the release's easyrmm-agent-linux-$arch"
  [ "$(stat -c %a "$x/usr/libexec/easyrmm-agent/easyrmm-agent")" = 755 ] || die "$deb: the agent is not mode 0755"
  [ "$(readlink "$x/usr/sbin/easyrmm-agent")" = ../libexec/easyrmm-agent/easyrmm-agent ] || die "$deb: /usr/sbin/easyrmm-agent is not the link"
  [ "$(stat -c %a "$x/etc/easyrmm-agent")" = 700 ] || die "$deb: /etc/easyrmm-agent is not mode 0700"
  [ -z "$(find "$x/etc/easyrmm-agent" -mindepth 1)" ] || die "$deb ships a file in /etc/easyrmm-agent"
  [ ! -e "$x/usr/local" ] && [ ! -e "$x/var" ] || die "$deb ships files in /usr/local or /var"
  for s in postinst prerm postrm; do [ -x "$work/$arch.ctl/$s" ] || die "$deb has no executable $s"; done
  [ "$(dpkg-deb -f "$deb" Package)" = easyrmm-agent ] || die "$deb: wrong package name"
  [ "$(dpkg-deb -f "$deb" Architecture)" = "$arch" ] || die "$deb: wrong architecture"
  [ -z "$(dpkg-deb -f "$deb" Depends)" ] || die "$deb has dependencies"
  n=$((n + 1))
done
echo "check-debs: $n DEBs in $dir carry the release's agents"
