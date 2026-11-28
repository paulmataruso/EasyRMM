#!/bin/sh
# Prints the RPM version for an agent version: easyrmm-v1.2.3 -> 1.2.3, v1.2.3-rc.1 -> 1.2.3~rc.1 (the tilde sorts
# a candidate first), v1.2.3-edge.5-gabc -> 1.2.3~edge.5.gabc; "dev" or anything not starting with a digit -> 0~<it>.
set -eu
[ $# -eq 1 ] || { echo "usage: rpm-version.sh <version>" >&2; exit 2; }
v=${1#easyrmm-}
v=${v#v}
case $v in [0-9]*) ;; *) v=0-$v ;; esac
v=$(printf '%s' "$v" | sed -e 's/-/~/' -e 's/-/./g' -e 's/[^0-9A-Za-z.~+_]/./g')
printf '%s\n' "$v"
