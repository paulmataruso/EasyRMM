#!/bin/sh
# Prints the MSI ProductVersion for an agent version: easyrmm-v1.2.3 -> 1.2.3. A candidate's or an edge build's suffix
# has no room in an MSI version, so v1.2.3-rc.1 -> 1.2.3 (the release replaces its candidate: the MSI allows the same
# version to upgrade). "dev" or anything not starting with a digit -> 0.0.0. Windows Installer ignores the fourth field,
# so only three are kept; major and minor must be below 256 and the build below 65536.
set -eu
[ $# -eq 1 ] || { echo "usage: msi-version.sh <version>" >&2; exit 2; }
v=${1#easyrmm-}
v=${v#v}
case $v in
  [0-9]*) ;;
  *) echo 0.0.0; exit 0 ;;
esac
core=${v%%[!0-9.]*}
IFS=. read -r a b c _ <<EOF
$core
EOF
a=${a:-0} b=${b:-0} c=${c:-0}
if [ "$a" -gt 255 ] || [ "$b" -gt 255 ] || [ "$c" -gt 65535 ]; then
  echo "version $1 does not fit an MSI version (major and minor below 256, build below 65536)" >&2
  exit 1
fi
printf '%s.%s.%s\n' "$a" "$b" "$c"
