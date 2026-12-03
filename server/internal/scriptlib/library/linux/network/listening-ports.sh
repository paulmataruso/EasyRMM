#!/usr/bin/env bash
# Lists the TCP and UDP ports this computer listens on, with the program behind each.
#
# EasyRMM built-in script linux.network.listening-ports. Read-only.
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

# Each tool's lines are turned into "protocol|address|port|program (pid ...)".
if have ss; then
    # ss -tulnp: "tcp LISTEN 0 4096 0.0.0.0:22 0.0.0.0:* users:(("sshd",pid=812,fd=3),("systemd",pid=1,fd=99))"
    listeners=$(ss -t -u -l -n -p 2>/dev/null | awk '
        $1 != "tcp" && $1 != "udp" { next }
        {
            local = $5
            if (!match(local, /:[^:]*$/)) next
            address = substr(local, 1, RSTART - 1)
            port = substr(local, RSTART + 1)
            programs = ""
            rest = $0
            split("", pids)
            split("", order)
            names = 0
            while (match(rest, /"[^"]*",pid=[0-9]+/)) {
                entry = substr(rest, RSTART + 1, RLENGTH - 1)
                rest = substr(rest, RSTART + RLENGTH)
                cut = index(entry, "\",pid=")
                name = substr(entry, 1, cut - 1)
                pid = substr(entry, cut + 6)
                if (!(name in pids)) { pids[name] = pid; order[++names] = name; more[name] = 0 }
                else if (pids[name] != pid) more[name]++
            }
            for (i = 1; i <= names; i++) {
                name = order[i]
                programs = programs (i > 1 ? ", " : "") name " (pid " pids[name] (more[name] > 0 ? " and " more[name] " more" : "") ")"
            }
            print $1 "|" address "|" port "|" (programs == "" ? "-" : programs)
        }')
    tool="ss"
elif have netstat; then
    # netstat -tulnp: "tcp 0 0 0.0.0.0:22 0.0.0.0:* LISTEN 812/sshd" and "udp 0 0 0.0.0.0:68 0.0.0.0:* 640/dhclient"
    listeners=$(netstat -t -u -l -n -p 2>/dev/null | awk '
        $1 !~ /^(tcp|udp)/ { next }
        {
            protocol = substr($1, 1, 3)
            local = $4
            if (!match(local, /:[^:]*$/)) next
            address = substr(local, 1, RSTART - 1)
            port = substr(local, RSTART + 1)
            owner = (protocol == "tcp") ? $7 : $6
            program = "-"
            cut = index(owner, "/")
            if (cut > 1) {
                # netstat shows the start of the process title, which for some is "sshd: ...".
                name = substr(owner, cut + 1)
                sub(/:$/, "", name)
                program = name " (pid " substr(owner, 1, cut - 1) ")"
            }
            print protocol "|" address "|" port "|" program
        }')
    tool="netstat"
else
    echo "Result: the listening ports cannot be listed here: neither ss (iproute2) nor netstat (net-tools) is installed."
    exit 0
fi

if [ -z "$listeners" ]; then
    echo "Result: this computer listens on no TCP or UDP port."
    exit 0
fi

# One line for each protocol, address and port, sorted by protocol and port; who can reach it is told by the address.
rows=$(printf '%s\n' "$listeners" | sort -t '|' -k 1,1 -k 3,3n -k 2,2 | awk -F '|' '
    {
        key = $1 "|" $2 "|" $3
        if (key == last) next
        last = key
        address = $2
        gsub(/[][]/, "", address)
        reach = "the network"
        if (address ~ /^127\./ || address == "::1" || address ~ /^::ffff:127\./) reach = "this computer only"
        if (address == "0.0.0.0") address = "0.0.0.0 (every IPv4 address)"
        else if (address == "::") address = ":: (every IPv6 address)"
        else if (address == "*") address = "* (every address)"
        print $1 "|" $3 "|" address "|" reach "|" $4
    }')
total=$(printf '%s\n' "$rows" | wc -l)
tcp=$(printf '%s\n' "$rows" | grep -c '^tcp|')
udp=$(printf '%s\n' "$rows" | grep -c '^udp|')
open=$(printf '%s\n' "$rows" | awk -F '|' '$4 == "the network" { n++ } END { print n + 0 }')

{
    echo "Protocol|Port|Address|Open to|Program"
    printf '%s\n' "$rows" | head -n 300
} | table
[ "$total" -gt 300 ] && echo "... and $((total - 300)) more."
echo
[ "$tool" = "netstat" ] && echo "Listed with netstat, because ss is not installed."
echo "Result: $tcp TCP and $udp UDP listeners; $open of them are open to the network, unless a firewall blocks them."
exit 0
