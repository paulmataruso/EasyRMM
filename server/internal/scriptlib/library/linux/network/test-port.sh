#!/usr/bin/env bash
# Tests whether a TCP port of another computer accepts a connection from this one.
#
# EasyRMM built-in script linux.network.test-port. Read-only: it opens a connection to the port and closes it
# again without sending anything.
# Exit code 0: the port accepted the connection. Exit code 1: the name does not resolve, or the port did not accept.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

host=""
port=""
wait_seconds=5
while [ $# -gt 0 ]; do
    case "$1" in
        --host)
            [ $# -ge 2 ] || { echo "The option --host needs a value." >&2; exit 2; }
            host="$2"
            shift 2
            ;;
        --port)
            [ $# -ge 2 ] || { echo "The option --port needs a value." >&2; exit 2; }
            port="$2"
            shift 2
            ;;
        --timeout-seconds)
            [ $# -ge 2 ] || { echo "The option --timeout-seconds needs a value." >&2; exit 2; }
            wait_seconds="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
if [ -z "$host" ] || [ -z "$port" ]; then
    echo "The options --host and --port are required, such as --host server.example.com --port 443." >&2
    exit 2
fi
# A host name or an address: letters, digits, dots, dashes and underscores, and colons for IPv6. Nothing that a
# program could take for an option or a path.
case "$host" in
    -* | .* | *[!A-Za-z0-9._:-]*)
        echo "The value of --host must be a host name or an address, such as server.example.com or 192.0.2.10." >&2
        exit 2
        ;;
esac
if [ "${#host}" -gt 253 ]; then
    echo "The value of --host is longer than a host name can be." >&2
    exit 2
fi
case "$port" in
    *[!0-9]* | ??????*) echo "The value of --port must be a whole number from 1 to 65535." >&2; exit 2 ;;
esac
port=$((10#$port))
if [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
    echo "The value of --port must be a whole number from 1 to 65535." >&2
    exit 2
fi
case "$wait_seconds" in
    '' | *[!0-9]* | ???*) echo "The value of --timeout-seconds must be a whole number from 1 to 60." >&2; exit 2 ;;
esac
wait_seconds=$((10#$wait_seconds))
if [ "$wait_seconds" -lt 1 ] || [ "$wait_seconds" -gt 60 ]; then
    echo "The value of --timeout-seconds must be a whole number from 1 to 60." >&2
    exit 2
fi

# --- The addresses behind the name, the way programs resolve it: /etc/hosts first, then DNS ---
is_address=0
case "$host" in
    *:*) is_address=1 ;;
    *[!0-9.]*) ;;
    *) is_address=1 ;;
esac
if [ "$is_address" -eq 1 ]; then
    addresses=$host
else
    addresses=$(timeout 20 getent ahosts "$host" 2>/dev/null | awk '{ print $1 }' | awk '!seen[$0]++')
    if [ -z "$addresses" ]; then
        echo "$host does not resolve."
        echo
        echo "Result: $host port $port was not tested: the name does not resolve."
        exit 1
    fi
    echo "$host resolves to: $(printf '%s\n' "$addresses" | head -n 8 | tr '\n' ' ' | sed 's/ $//')"
fi

# --- The connection, opened by bash itself. The host and the port are handed to the inner bash as its arguments
# 1 and 2, not written into its command. It tries the name's addresses in turn, as any program does. ---
started=$(date +%s%N)
message=$(timeout "$wait_seconds" bash -c "exec 3<>\"/dev/tcp/\$1/\$2\"" _ "$host" "$port" 2>&1)
code=$?
ended=$(date +%s%N)
elapsed=$(((ended - started) / 1000000))

if [ "$code" -eq 0 ]; then
    echo "TCP port $port: open (connected in $elapsed ms)"
    echo
    echo "Result: $host port $port is open: the connection was accepted in $elapsed ms."
    exit 0
fi
if [ "$code" -eq 124 ]; then
    echo "TCP port $port: no answer within $wait_seconds seconds"
    echo
    echo "Result: $host port $port did not answer within $wait_seconds seconds: a firewall drops the connection, or the computer is off or not reachable."
    exit 1
fi
# bash says why on its first line: "bash: connect: Connection refused".
reason=$(printf '%s\n' "$message" | head -n 1)
reason=${reason##*: }
echo "TCP port $port: ${reason:-the connection failed}"
echo
case "$reason" in
    *refused*) echo "Result: $host port $port is closed: the computer answered and refused the connection, so nothing listens on that port or a firewall rejects it." ;;
    *) echo "Result: $host port $port could not be reached: ${reason:-the connection failed}." ;;
esac
exit 1
