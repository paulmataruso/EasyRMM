#!/usr/bin/env bash
# Tests the way to the internet: a default route, a name that resolves, and a TCP connection to port 443 of it.
#
# EasyRMM built-in script linux.network.connectivity-check. Read-only: it opens a connection to the target and
# closes it again without sending anything.
# Exit code 0: the name resolves and a connection opens. Exit code 1: the name does not resolve, or no connection opens.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

target="example.com"
while [ $# -gt 0 ]; do
    case "$1" in
        --target)
            [ $# -ge 2 ] || { echo "The option --target needs a value." >&2; exit 2; }
            target="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
# A host name or an address: letters, digits, dots, dashes and underscores, and colons for IPv6. Nothing that a
# program could take for an option or a path.
case "$target" in
    '' | -* | .* | *[!A-Za-z0-9._:-]*)
        echo "The value of --target must be a host name or an address, such as example.com or 192.0.2.10." >&2
        exit 2
        ;;
esac
if [ "${#target}" -gt 253 ]; then
    echo "The value of --target is longer than a host name can be." >&2
    exit 2
fi

have() {
    command -v "$1" >/dev/null 2>&1
}

port=443
wait_seconds=10

# Opens a TCP connection with bash itself and closes it. The address and port are handed to the inner bash as its
# arguments 1 and 2, not written into its command. Sets "outcome" to what happened and returns 0 when the
# connection opened.
connect() {
    local started ended message code
    started=$(date +%s%N)
    message=$(timeout "$wait_seconds" bash -c "exec 3<>\"/dev/tcp/\$1/\$2\"" _ "$1" "$port" 2>&1)
    code=$?
    ended=$(date +%s%N)
    if [ "$code" -eq 0 ]; then
        outcome="connected in $(((ended - started) / 1000000)) ms"
        return 0
    fi
    if [ "$code" -eq 124 ]; then
        outcome="no answer within $wait_seconds seconds"
    else
        # bash says why on its first line: "bash: connect: Connection refused".
        message=$(printf '%s\n' "$message" | head -n 1)
        outcome="failed: ${message##*: }"
    fi
    return 1
}

# --- Default route ---
echo "== Default route =="
route4=""
route6=""
if have ip; then
    route4=$(ip -4 route show default 2>/dev/null | head -n 1 | sed 's/ *$//')
    route6=$(ip -6 route show default 2>/dev/null | head -n 1 | sed 's/ *$//')
    if [ -z "$route4$route6" ]; then
        echo "None: this computer reaches only its own networks."
    else
        [ -n "$route4" ] && echo "IPv4: $route4"
        [ -n "$route6" ] && echo "IPv6: $route6"
    fi
else
    echo "Not known without the ip command."
fi
echo

# --- Name ---
echo "== Name =="
address4=""
address6=""
case "$target" in
    *:*) address6=$target ;;
    *[!0-9.]*) ;;
    *) address4=$target ;;
esac
if [ -n "$address4$address6" ]; then
    echo "$target is an address; there is no name to resolve."
else
    # The way programs resolve a name: /etc/hosts first, then DNS.
    addresses=$(timeout 20 getent ahosts "$target" 2>/dev/null | awk '{ print $1 }' | awk '!seen[$0]++')
    if [ -z "$addresses" ]; then
        echo "$target does not resolve."
        echo
        if [ -z "$route4$route6" ] && have ip; then
            echo "Result: $target does not resolve, and there is no default route: this computer is not connected to the internet."
        else
            echo "Result: $target does not resolve: DNS does not answer, or the name is wrong."
        fi
        exit 1
    fi
    address4=$(printf '%s\n' "$addresses" | grep -v ':' | head -n 1)
    address6=$(printf '%s\n' "$addresses" | grep ':' | head -n 1)
    echo "$target resolves to: $(printf '%s\n' "$addresses" | head -n 8 | tr '\n' ' ' | sed 's/ $//')"
fi
echo

# --- Connection: once over IPv4 and once over IPv6, where the name has such an address ---
echo "== Connection to port $port =="
opened=0
tried=""
if [ -n "$address4" ]; then
    if connect "$address4"; then opened=$((opened + 1)); fi
    echo "IPv4 $address4: $outcome"
    tried="IPv4 $outcome"
fi
if [ -n "$address6" ]; then
    if [ -z "$route6" ] && have ip && [ -n "$address4" ]; then
        echo "IPv6 $address6: not tried, this computer has no IPv6 default route"
    else
        if connect "$address6"; then opened=$((opened + 1)); fi
        echo "IPv6 $address6: $outcome"
        tried="${tried:+$tried; }IPv6 $outcome"
    fi
fi
echo

if [ "$opened" -eq 0 ]; then
    echo "Result: no connection to $target port $port could be opened ($tried)."
    exit 1
fi
echo "Result: $target is reachable on port $port ($tried)."
exit 0
