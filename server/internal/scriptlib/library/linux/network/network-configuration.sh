#!/usr/bin/env bash
# Shows the network configuration: interfaces with state, MAC and addresses, default routes, DNS servers and names.
#
# EasyRMM built-in script linux.network.configuration. Read-only.
# Exit code 0 always. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

have() {
    command -v "$1" >/dev/null 2>&1
}

pair() {
    printf '%-18s %s\n' "$1:" "$2"
}

# Prints lines of fields separated by "|" as a table whose columns are as wide as their widest value.
table() {
    awk -F '|' '
        {
            for (i = 1; i <= NF; i++) {
                cell[NR, i] = $i
                if (length($i) > width[i]) width[i] = length($i)
            }
            if (NF > columns) columns = NF
        }
        END {
            for (r = 1; r <= NR; r++) {
                line = ""
                for (i = 1; i <= columns; i++) line = line sprintf("%-" width[i] "s  ", cell[r, i])
                sub(/ +$/, "", line)
                print line
            }
        }'
}

# --- Interfaces ---
echo "== Interfaces =="
with_address=0
route4=""
route6=""
if have ip; then
    rows=""
    listed=0
    hidden=0
    while read -r name state addresses; do
        [ -n "$name" ] || continue
        name=${name%%@*}
        # Addresses that reach beyond the cable: IPv6 link-local ones (fe80::) are on every interface and say nothing.
        shown=""
        for address in $addresses; do
            case "$address" in
                fe80:*) continue ;;
            esac
            shown="${shown:+$shown, }$address"
        done
        # Every running container adds a "veth" interface without an address of its own; they are counted, not listed.
        if [ -z "$shown" ] && [ "${name#veth}" != "$name" ]; then
            hidden=$((hidden + 1))
            continue
        fi
        [ -n "$shown" ] && [ "$name" != "lo" ] && with_address=$((with_address + 1))
        mac=""
        [ -r "/sys/class/net/$name/address" ] && mac=$(head -n 1 "/sys/class/net/$name/address" 2>/dev/null)
        [ "$mac" = "00:00:00:00:00:00" ] && mac=""
        listed=$((listed + 1))
        [ "$listed" -le 100 ] && rows="${rows}${name}|${state}|${mac:--}|${shown:--}
"
    done <<EOF
$(ip -br addr show 2>/dev/null)
EOF
    if [ "$listed" -eq 0 ]; then
        echo "No interface was found."
    else
        {
            echo "Name|State|MAC|Addresses"
            printf '%s' "$rows"
        } | table
        [ "$listed" -gt 100 ] && echo "... and $((listed - 100)) more."
    fi
    [ "$hidden" -gt 0 ] && echo "Not listed: $hidden interfaces of containers (veth) without an address."
    route4=$(ip -4 route show default 2>/dev/null | sed 's/ *$//')
    route6=$(ip -6 route show default 2>/dev/null | sed 's/ *$//')
else
    echo "The interfaces are listed where the ip command (iproute2) is installed."
fi
echo

# --- Default routes ---
echo "== Default routes =="
if [ -z "$route4$route6" ]; then
    if have ip; then echo "None: this computer reaches only its own networks."; else echo "Not known without the ip command."; fi
else
    [ -n "$route4" ] && printf '%s\n' "$route4" | head -n 10 | sed 's/^/IPv4: /'
    [ -n "$route6" ] && printf '%s\n' "$route6" | head -n 10 | sed 's/^/IPv6: /'
fi
echo

# --- DNS ---
# Programs ask the servers in /etc/resolv.conf. Where systemd-resolved runs, that is its own local address, and the
# servers it asks in turn are in the file it keeps under /run.
echo "== DNS =="
servers_of() {
    [ -r "$1" ] || return 0
    awk '$1 == "nameserver" { printf "%s%s", sep, $2; sep = ", " }' "$1" 2>/dev/null
}
configured=$(servers_of /etc/resolv.conf)
search=""
if [ -r /etc/resolv.conf ]; then
    search=$(awk '$1 == "search" || $1 == "domain" { for (i = 2; i <= NF; i++) if ($i != ".") { printf "%s%s", sep, $i; sep = ", " } }' /etc/resolv.conf 2>/dev/null)
fi
upstream=""
if have systemctl && systemctl is-active --quiet systemd-resolved.service 2>/dev/null; then
    upstream=$(servers_of /run/systemd/resolve/resolv.conf)
fi
pair "Servers" "${configured:-none (no nameserver in /etc/resolv.conf)}"
if [ -n "$upstream" ]; then
    pair "Asked in turn" "$upstream (through systemd-resolved)"
fi
pair "Search domains" "${search:-none}"
echo

# --- Names ---
echo "== Names =="
short=$(uname -n)
full=""
# Asking for the full name looks the short one up, which can hang when DNS does not answer.
if have hostname; then
    full=$(timeout 10 hostname -f 2>/dev/null)
elif have getent; then
    full=$(timeout 10 getent hosts "$short" 2>/dev/null | awk '{ print $2; exit }')
fi
pair "Host name" "$short"
if [ -z "$full" ]; then
    pair "Full name" "not known (the host name does not resolve)"
elif [ "$full" = "$short" ]; then
    pair "Full name" "$full (no domain part is set)"
else
    pair "Full name" "$full"
fi
echo

gateway=$(printf '%s\n' "$route4" | awk '$2 == "via" { print $3; exit }')
[ -n "$gateway" ] || gateway=$(printf '%s\n' "$route6" | awk '{ for (i = 1; i < NF; i++) if ($i == "via") { print $(i + 1); exit } }')
route_text="none"
if [ -n "$gateway" ]; then
    route_text="via $gateway"
elif [ -n "$route4$route6" ]; then
    route_text="set, without a gateway address"
fi
dns_text=${upstream:-$configured}
if [ "$with_address" -eq 1 ]; then
    interfaces_text="1 interface with an address"
else
    interfaces_text="$with_address interfaces with an address"
fi
if have ip; then
    echo "Result: $interfaces_text; default route $route_text; DNS ${dns_text:-none}."
else
    echo "Result: the interfaces and routes are not known without the ip command; DNS ${dns_text:-none}."
fi
exit 0
