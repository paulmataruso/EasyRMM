#!/usr/bin/env bash
# Prints the EASYRMM_LISTEN_HTTPS a test deployment on this machine can use.
# Some GitHub-hosted runners run GitHub's egress proxy (outbound-proxy) on
# 127.0.0.2:443 (actions/runner-images#15496). Linux then refuses the server's
# default wildcard bind, so the server is given 127.0.0.1:443, which such a
# listener leaves free. The proxy is GitHub's and is left running.
#
# Prints ":443" (the default) when nothing listens on 443 and "127.0.0.1:443"
# when only another address holds it. Fails when neither would bind, or when
# anything listens on 80. The holders go to stderr. Uses sudo to name them.
set -euo pipefail

as_root() {
  if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo "$@"; fi
}
# holders PORT: every TCP listener on it, on any address.
holders() { as_root ss -ltnpH "( sport = :$1 )"; }

http=$(holders 80)
if [ -n "$http" ]; then
  printf 'Port 80 is in use; the deployment needs it:\n%s\n' "$http" >&2
  exit 1
fi
https=$(holders 443)
if [ -z "$https" ]; then
  echo ":443"
  exit 0
fi
printf 'Port 443 has a listener:\n%s\n' "$https" >&2
# The local addresses that also stop a bind of 127.0.0.1:443.
if awk '{ print $4 }' <<< "$https" |
  grep -qE '^(127\.0\.0\.1|0\.0\.0\.0|\*|\[::\]|\[::ffff:(127\.0\.0\.1|0\.0\.0\.0)\]):443$'; then
  echo "it also holds 127.0.0.1:443; the deployment cannot start" >&2
  exit 1
fi
echo "127.0.0.1:443"
