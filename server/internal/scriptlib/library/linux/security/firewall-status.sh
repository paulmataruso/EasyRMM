#!/usr/bin/env bash
# Shows which firewall is in use (firewalld, ufw, nftables or iptables), whether it is on, and what it lets in.
#
# EasyRMM built-in script linux.security.firewall-status. Read-only.
# Exit code 0 always: a computer without a firewall is said so, not failed.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

max_lines=60
installed=""
note_installed() { installed="${installed:+$installed, }$1"; }

# Prints standard input indented, at most $max_lines lines, saying how many more there were.
indent_capped() {
    awk -v max="$max_lines" '
        NR <= max { gsub(/\t/, "    "); sub(/ +$/, ""); print ($0 == "" ? "" : "    " $0) }
        END { if (NR > max) print "    ... and " NR - max " more lines." }'
}

# --- firewalld (RHEL family, and where an administrator chose it) --------------------------------------------
if command -v firewall-cmd >/dev/null 2>&1; then
    state=$(firewall-cmd --state 2>&1)
    if [ "$state" = "running" ]; then
        default_zone=$(firewall-cmd --get-default-zone 2>/dev/null)
        # Zones with an interface or a source, and the default zone, which takes everything else.
        zones=$(
            {
                firewall-cmd --get-active-zones 2>/dev/null | awk '/^[^ ]/ { print $1 }'
                printf '%s\n' "$default_zone"
            } | awk 'NF && !seen[$0]++'
        )
        echo "== Firewall: firewalld =="
        echo "State: running. Default zone: ${default_zone:-unknown}."
        echo "A zone lets in the services and ports it lists; everything else is refused (target default or REJECT)"
        echo "or dropped (target DROP). A zone with the target ACCEPT lets everything in."
        echo
        let_in=""
        open_zone=""
        while IFS= read -r zone; do
            [ -n "$zone" ] || continue
            listing=$(firewall-cmd --zone="$zone" --list-all 2>/dev/null)
            printf '%s\n' "$listing" | awk 'NF' | indent_capped
            echo
            services=$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*services:[[:space:]]*//p')
            ports=$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*ports:[[:space:]]*//p')
            target=$(printf '%s\n' "$listing" | sed -n 's/^[[:space:]]*target:[[:space:]]*//p')
            [ "$target" != "ACCEPT" ] || open_zone="${open_zone:+$open_zone, }$zone"
            allowed=$(printf '%s %s\n' "$services" "$ports" | awk '{ $1 = $1; print }')
            rich=$(printf '%s\n' "$listing" | grep -c '^[[:space:]]*rule ')
            [ "$rich" -eq 0 ] || allowed="${allowed:+$allowed }(and rich rules: $rich)"
            let_in="${let_in:+$let_in; }zone $zone: ${allowed:-nothing}"
        done <<EOF
$zones
EOF
        if [ -n "$open_zone" ]; then
            echo "Result: firewalld is on, but the zone $open_zone accepts everything; $let_in."
        else
            echo "Result: firewalld is on and lets in: $let_in."
        fi
        exit 0
    fi
    note_installed "firewalld (not running)"
fi

# --- ufw (Ubuntu and Debian) ---------------------------------------------------------------------------------
if command -v ufw >/dev/null 2>&1; then
    status=$(ufw status verbose 2>&1)
    if printf '%s\n' "$status" | grep -q '^Status: active'; then
        echo "== Firewall: ufw =="
        printf '%s\n' "$status" | indent_capped
        echo
        default_in=$(printf '%s\n' "$status" | sed -n 's/^Default: \([a-z]*\) (incoming).*/\1/p')
        allowing=$(printf '%s\n' "$status" | grep -c -E '[[:space:]](ALLOW|LIMIT)( IN)?[[:space:]]')
        case "$default_in" in
            deny | reject) echo "Result: ufw is on; incoming connections are refused unless a rule allows them, and $allowing rules do." ;;
            allow) echo "Result: ufw is on, but it allows incoming connections by default ($allowing rules allow more)." ;;
            *) echo "Result: ufw is on; $allowing rules let connections in." ;;
        esac
        exit 0
    fi
    note_installed "ufw (inactive)"
fi

# --- nftables and iptables rules without a front end ---------------------------------------------------------
# What counts is what the kernel holds. nft shows every rule, also those that iptables put there on a system
# where iptables is the nftables variant; only the older "legacy" iptables has tables that nft does not show.
chains=0
rules=0
dropping=0
#
# This script must only look. Asking nft or iptables about a part of the kernel that is not loaded makes the kernel
# load it, and asking legacy iptables for a table that does not exist creates it. So each is asked only where its
# part is there already; where it is not, there are no rules to find.
report=""
if command -v nft >/dev/null 2>&1; then
    note_installed "nftables"
fi
if command -v nft >/dev/null 2>&1 && [ -d /sys/module/nf_tables ]; then
    # Every chain that is hooked to incoming packets, with its default policy and its rules.
    parsed=$(nft list ruleset 2>/dev/null | awk '
        /^table / { table = $2 " " $3; next }
        /^[ \t]*chain / { chain = $2; hooked = 0; next }
        /hook input/ {
            hooked = 1
            policy = "accept"
            if (match($0, /policy [a-z]+/)) policy = substr($0, RSTART + 7, RLENGTH - 7)
            print "CHAIN\t" table "\t" chain "\t" policy
            next
        }
        /^[ \t]*[}]/ { hooked = 0; next }
        hooked && NF { line = $0; sub(/^[ \t]+/, "", line); print "RULE\t" line }')
    if [ -n "$parsed" ]; then
        chains=$(printf '%s\n' "$parsed" | grep -c '^CHAIN')
        rules=$(printf '%s\n' "$parsed" | grep -c '^RULE')
        dropping=$(printf '%s\n' "$parsed" | awk -F '\t' '$1 == "CHAIN" && $4 != "accept"' | wc -l)
        report=$(printf '%s\n' "$parsed" | awk -F '\t' '
            $1 == "CHAIN" { print "nftables table " $2 ", chain " $3 ": packets that match no rule: " $4; next }
            { print "    " $2 }')
    fi
fi

legacy=""
for tool in iptables ip6tables; do
    command -v "$tool" >/dev/null 2>&1 || continue
    case ", $installed, " in
        *", iptables, "*) ;;
        *) note_installed "iptables" ;;
    esac
    program=$tool
    kind="legacy"
    case "$("$tool" -V 2>/dev/null)" in
        *nf_tables*)
            # The nftables variant shows the rules nft showed above; its legacy twin, where there is one, does not.
            if command -v nft >/dev/null 2>&1; then
                command -v "$tool-legacy" >/dev/null 2>&1 || continue
                program="$tool-legacy"
            else
                kind="nftables"
            fi
            ;;
    esac
    if [ "$kind" = "legacy" ]; then
        # The kernel lists the legacy tables that exist, here in /proc/net/ip_tables_names and ip6_tables_names.
        grep -qx filter "/proc/net/${tool%tables}_tables_names" 2>/dev/null || continue
    else
        [ -d /sys/module/nf_tables ] || continue
    fi
    listing=$("$program" -S INPUT 2>/dev/null) || continue
    policy=$(printf '%s\n' "$listing" | sed -n 's/^-P INPUT //p')
    count=$(printf '%s\n' "$listing" | grep -c '^-A INPUT')
    if [ "$policy" != "ACCEPT" ] || [ "$count" -gt 0 ]; then
        chains=$((chains + 1))
        rules=$((rules + count))
        [ "$policy" = "ACCEPT" ] || dropping=$((dropping + 1))
        legacy="$legacy$program, chain INPUT: packets that match no rule: $policy
$(printf '%s\n' "$listing" | grep '^-A INPUT' | sed 's/^/    /')
"
    fi
done

if [ "$dropping" -gt 0 ] || [ "$rules" -gt 0 ]; then
    echo "== Firewall: rules in the kernel, without firewalld or ufw =="
    echo "The chains that incoming packets go through. A rule may send packets on to another chain (jump, goto),"
    echo "which is not followed here."
    echo
    printf '%s\n%s' "$report" "$legacy" | awk 'NF' | awk -v max="$max_lines" '
        NR <= max { print }
        END { if (NR > max) print "... and " NR - max " more lines." }'
    echo
    if [ "$dropping" -gt 0 ]; then
        echo "Result: a packet filter is on: incoming packets that no rule allows are refused (chains for incoming packets: $chains, rules in them: $rules)."
    else
        echo "Result: rules filter some incoming packets (rules: $rules), but packets that no rule names are accepted."
    fi
    exit 0
fi

echo "== Firewall =="
if [ -n "$installed" ]; then
    echo "Installed: $installed. None of them filters incoming packets."
else
    echo "Neither firewalld, ufw, nftables nor iptables is installed."
fi
echo
echo "Result: no firewall is active on this computer; every port a program listens on can be reached."
exit 0
