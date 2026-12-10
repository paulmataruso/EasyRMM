#!/bin/sh
# Starts sharkd on a Unix socket in /run/pcapview, which the EasyRMM server
# shares, and stays up as long as sharkd does. sharkd forks one process per
# connection; the server opens one connection per capture it shows. The
# socket is made group-writable by the umask: the server runs as the same user.
set -eu
umask 007
sock=/run/pcapview/sharkd.sock
rm -f "$sock"

# Wireshark 4.6 and later run in the foreground with --foreground; the
# versions before it (Debian's 4.0 and 4.4) detach, so this script watches
# the process.
if /usr/bin/sharkd --help 2>&1 | grep -q -- '--foreground'; then
  exec /usr/bin/sharkd -a "unix:$sock" --foreground
fi

/usr/bin/sharkd "unix:$sock"

running() {
  for p in /proc/[0-9]*; do
    case "$(tr '\0' ' ' < "$p/cmdline" 2>/dev/null)" in
      "/usr/bin/sharkd "*|"sharkd "*) return 0 ;;
    esac
  done
  return 1
}

for _ in 1 2 3 4 5 6 7 8 9 10; do
  [ -S "$sock" ] && break
  sleep 1
done
while [ -S "$sock" ] && running; do
  sleep 2
done
echo "sharkd ended" >&2
exit 1
