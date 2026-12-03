#!/usr/bin/env bash
# Looks a name up in DNS and shows the records that come back; fails when there is no answer.
#
# EasyRMM built-in script linux.network.dns-lookup. Read-only.
# Exit code 0: records of the asked type came back, or the type cannot be looked up without dig or host.
# Exit code 1: the name does not exist, has no record of that type, or no DNS server answered.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

name=""
type="A"
server=""
while [ $# -gt 0 ]; do
    case "$1" in
        --name)
            [ $# -ge 2 ] || { echo "The option --name needs a value." >&2; exit 2; }
            name="$2"
            shift 2
            ;;
        --type)
            [ $# -ge 2 ] || { echo "The option --type needs a value." >&2; exit 2; }
            type="$2"
            shift 2
            ;;
        --server)
            [ $# -ge 2 ] || { echo "The option --server needs a value." >&2; exit 2; }
            server="$2"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

# Names and addresses only: letters, digits, dots, dashes and underscores, and colons for IPv6. Nothing that dig
# or host could take for an option.
valid_name() {
    case "$1" in
        '' | -* | *[!A-Za-z0-9._:-]*) return 1 ;;
    esac
    [ "${#1}" -le 253 ]
}
if [ -z "$name" ]; then
    echo "The option --name is required: the name to look up, such as example.com." >&2
    exit 2
fi
if ! valid_name "$name"; then
    echo "The value of --name must be a host name or an address, such as example.com or 192.0.2.10." >&2
    exit 2
fi
type=$(printf '%s' "$type" | tr '[:lower:]' '[:upper:]')
case "$type" in
    A | AAAA | CNAME | MX | TXT | NS | SRV | PTR | SOA) ;;
    *) echo "The value of --type must be one of A, AAAA, CNAME, MX, TXT, NS, SRV, PTR, SOA." >&2; exit 2 ;;
esac
if [ -n "$server" ] && ! valid_name "$server"; then
    echo "The value of --server must be a host name or an address, such as 192.0.2.53." >&2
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

# An address asked for its name (PTR) is looked up in reverse.
reverse=0
if [ "$type" = "PTR" ]; then
    case "$name" in
        *:*) reverse=1 ;;
        *[!0-9.]*) ;;
        *) reverse=1 ;;
    esac
fi

asked="the DNS servers this computer uses"
[ -n "$server" ] && asked="the DNS server $server"
printf '%-10s %s\n' "Question:" "$type $name"

records=""
matching=0
problem=""

if have dig; then
    printf '%-10s %s\n' "Asked:" "$asked, with dig"
    arguments=(+noall +comments +answer +time=5 +tries=2)
    [ -n "$server" ] && arguments+=("@$server")
    if [ "$reverse" -eq 1 ]; then
        arguments+=(-x "$name")
    else
        arguments+=(-t "$type" -q "$name")
    fi
    answer=$(timeout 60 dig "${arguments[@]}" 2>&1)
    code=$?
    status=$(printf '%s\n' "$answer" | sed -n 's/^.*status: \([A-Z]*\),.*$/\1/p' | head -n 1)
    # The answers are the lines that are not comments: "example.com. 300 IN A 192.0.2.10".
    records=$(printf '%s\n' "$answer" | awk '!/^;/ && NF >= 5 && $3 == "IN" {
        value = $0
        sub(/^[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+[^ \t]+[ \t]+/, "", value)
        gsub(/\|/, "/", value)
        print $1 "|" $2 "|" $4 "|" value
    }')
    matching=$(printf '%s\n' "$records" | awk -F '|' -v type="$type" '$3 == type { n++ } END { print n + 0 }')
    if [ -z "$status" ]; then
        problem="no DNS server answered"
        if printf '%s\n' "$answer" | grep -q "couldn't get address"; then
            problem="the DNS server $server could not be found by its name"
        elif [ "$code" -eq 124 ]; then
            problem="no DNS server answered within a minute"
        fi
    elif [ "$status" = "NXDOMAIN" ]; then
        problem="the name does not exist (NXDOMAIN)"
    elif [ "$status" != "NOERROR" ]; then
        problem="the DNS server answered with an error ($status)"
    fi
    [ -n "$status" ] && printf '%-10s %s\n' "Status:" "$status"
elif have host; then
    printf '%-10s %s\n' "Asked:" "$asked, with host"
    arguments=(-W 5)
    [ "$reverse" -eq 1 ] || arguments+=(-t "$type")
    arguments+=("$name")
    [ -n "$server" ] && arguments+=("$server")
    answer=$(timeout 60 host "${arguments[@]}" 2>&1)
    code=$?
    # host says each record as a sentence; with a server it first says which server it used.
    case "$type" in
        A) phrase=" has address " ;;
        AAAA) phrase=" has IPv6 address " ;;
        CNAME) phrase=" is an alias for " ;;
        MX) phrase=" mail is handled by " ;;
        TXT) phrase=" descriptive text " ;;
        NS) phrase=" name server " ;;
        SRV) phrase=" has SRV record " ;;
        PTR) phrase=" domain name pointer " ;;
        SOA) phrase=" has SOA record " ;;
    esac
    records=$(printf '%s\n' "$answer" | grep -E ' (has address|has IPv6 address|is an alias for|mail is handled by|descriptive text|name server|has SRV record|domain name pointer|has SOA record) ')
    matching=$(printf '%s\n' "$records" | grep -c -F -- "$phrase")
    if printf '%s\n' "$answer" | grep -q 'NXDOMAIN'; then
        problem="the name does not exist (NXDOMAIN)"
    elif printf '%s\n' "$answer" | grep -q "couldn't get address"; then
        problem="the DNS server $server could not be found by its name"
    elif printf '%s\n' "$answer" | grep -q -E 'timed out|no servers could be reached|communications error' || [ "$code" -eq 124 ]; then
        problem="no DNS server answered"
    elif printf '%s\n' "$answer" | grep -q -E 'SERVFAIL|REFUSED'; then
        problem="the DNS server answered with an error"
    elif [ "$code" -ne 0 ]; then
        problem="host failed: $(printf '%s\n' "$answer" | sed '/^$/d' | tail -n 1)"
    fi
else
    # Without dig or host there is only the system's own name lookup, which gives addresses (and the name of an
    # address) and cannot be pointed at a server. It also reads /etc/hosts.
    printf '%-10s %s\n' "Asked:" "the system's name lookup, with getent (it also reads /etc/hosts)"
    echo
    if [ -n "$server" ]; then
        echo "Result: not looked up: asking the server $server needs dig or host (package dnsutils or bind-utils), which are not installed."
        exit 0
    fi
    case "$type" in
        A) answer=$(timeout 30 getent ahostsv4 "$name" 2>/dev/null | awk '{ print $1 }' | awk '!seen[$0]++') ;;
        AAAA) answer=$(timeout 30 getent ahostsv6 "$name" 2>/dev/null | awk '$1 !~ /^::ffff:/ { print $1 }' | awk '!seen[$0]++') ;;
        PTR)
            if [ "$reverse" -eq 1 ]; then
                answer=$(timeout 30 getent hosts "$name" 2>/dev/null | awk '{ print $2 }')
            else
                echo "Result: not looked up: without dig or host, a PTR lookup takes an address, such as 192.0.2.10."
                exit 0
            fi
            ;;
        *)
            echo "Result: not looked up: $type records need dig or host (package dnsutils or bind-utils), which are not installed; getent only looks up addresses."
            exit 0
            ;;
    esac
    if [ -z "$answer" ]; then
        # The system's lookup does not ask for IPv6 addresses on a computer that has none itself.
        if [ "$type" = "AAAA" ] && [ -z "$(ip -6 addr show scope global 2>/dev/null)" ]; then
            echo "Result: not looked up: this computer has no IPv6 address, so its own name lookup does not ask for AAAA records; that needs dig or host (package dnsutils or bind-utils)."
            exit 0
        fi
        echo "Result: no answer: $name has no $type record, or does not exist."
        exit 1
    fi
    printf '%s\n' "$answer" | head -n 50
    echo
    echo "Result: $name has $type records: $(printf '%s\n' "$answer" | head -n 5 | awk '{ printf "%s%s", sep, $0; sep = ", " }')."
    exit 0
fi
echo

if [ -n "$records" ]; then
    if have dig; then
        {
            echo "Name|TTL|Type|Value"
            printf '%s\n' "$records" | head -n 50
        } | table
    else
        printf '%s\n' "$records" | head -n 50
    fi
    total=$(printf '%s\n' "$records" | wc -l)
    [ "$total" -gt 50 ] && echo "... and $((total - 50)) more."
    echo
fi

if [ -n "$problem" ]; then
    echo "Result: no answer for $type $name: $problem."
    exit 1
fi
if [ "$matching" -eq 0 ]; then
    if [ -n "$records" ]; then
        echo "Result: no $type record for $name: only the other records above came back."
    else
        echo "Result: no $type record for $name: the name exists, but has no record of that type."
    fi
    exit 1
fi
if have dig; then
    values=$(printf '%s\n' "$records" | awk -F '|' -v type="$type" '$3 == type { print $4 }' | head -n 5 | awk '{ sub(/\.$/, ""); printf "%s%s", sep, $0; sep = ", " }')
    more=""
    [ "$matching" -gt 5 ] && more=" and $((matching - 5)) more"
    if [ "$matching" -eq 1 ]; then
        echo "Result: $name has 1 $type record: $values."
    else
        echo "Result: $name has $matching $type records: $values$more."
    fi
elif [ "$matching" -eq 1 ]; then
    echo "Result: $name has 1 $type record."
else
    echo "Result: $name has $matching $type records."
fi
exit 0
