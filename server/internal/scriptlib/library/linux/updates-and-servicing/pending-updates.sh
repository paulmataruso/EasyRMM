#!/usr/bin/env bash
# Lists the package updates that are waiting to be installed, and how many of them are security updates.
#
# EasyRMM built-in script linux.updates.pending. Read-only: it installs nothing and does not refresh the package
# lists; it reads the lists the computer already has and says how old they are.
# Exit code 0: the updates were listed (or there are none, or there are no lists to read).
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

max_rows=200
now=$(date +%s)

# Prints rows whose fields are separated by tabs as a table with aligned columns.
print_table() {
    awk -F '\t' '
        {
            rows[NR] = $0
            for (i = 1; i <= NF; i++) if (length($i) > width[i]) width[i] = length($i)
        }
        END {
            for (r = 1; r <= NR; r++) {
                count = split(rows[r], cell, FS)
                line = ""
                for (i = 1; i <= count; i++) line = line sprintf("%-" width[i] "s", cell[i]) (i < count ? "  " : "")
                sub(/ +$/, "", line)
                print line
            }
        }'
}

# Says when the newest of the files named on standard input was written: "2026-12-02 06:00 (3 days ago)", and
# sets lists_age to the days. Nothing on standard input: sets lists_age to -1.
lists_age=-1
lists_when=""
newest_of() {
    local stamp
    stamp=$(xargs -r -d '\n' stat -c %Y 2>/dev/null | sort -n | tail -n 1)
    [ -n "$stamp" ] || return 0
    lists_age=$(((now - stamp) / 86400))
    lists_when="$(date -d "@$stamp" '+%Y-%m-%d %H:%M') ($lists_age days ago)"
}

# Prints the table of updates (rows: package, installed, available, security, from) and the result line.
report() {
    local manager="$1" rows="$2" total security stale=""
    total=$(printf '%s\n' "$rows" | grep -c .)
    security=$(printf '%s\n' "$rows" | awk -F '\t' '$4 == "yes"' | wc -l)
    if [ "$total" -gt 0 ]; then
        printf 'Package\tInstalled\tAvailable\tSecurity\tFrom\n%s\n' "$(printf '%s\n' "$rows" | head -n "$max_rows")" | print_table
        [ "$total" -le "$max_rows" ] || echo "... and $((total - max_rows)) more that are not listed."
    else
        echo "None: every installed package is at the newest version the package lists know."
    fi
    echo
    [ "$lists_age" -lt 7 ] || stale=" The lists are $lists_age days old, so there may be more by now."
    if [ "$total" -eq 0 ]; then
        echo "Result: no update is waiting ($manager), going by package lists that are $lists_age days old.$stale"
    else
        echo "Result: $total packages can be upgraded ($manager), $security of them security updates, going by package lists that are $lists_age days old.$stale"
    fi
}

if command -v apt-get >/dev/null 2>&1 && command -v dpkg-query >/dev/null 2>&1; then
    # --- Debian and Ubuntu ---------------------------------------------------------------------------------
    newest_of <<EOF
$(find /var/lib/apt/lists -maxdepth 1 -type f \( -name '*Release' -o -name '*Packages*' \) 2>/dev/null)
EOF
    echo "== Updates waiting to be installed (apt) =="
    if [ "$lists_age" -lt 0 ]; then
        echo "This computer has no package lists (/var/lib/apt/lists is empty), so it does not know of any update."
        echo "They are fetched when apt next refreshes them; this script does not do that."
        echo
        echo "Result: the updates cannot be counted: this computer has no package lists yet."
        exit 0
    fi
    echo "Package lists last refreshed: $lists_when. This script does not refresh them."
    echo
    # A line of "apt list --upgradable" reads:
    #   openssl/stable-security 3.5.4-1~deb13u2 amd64 [upgradable from: 3.5.1-1]
    # The part after the slash names where the new version comes from; a security update comes from an archive
    # with "security" in its name.
    rows=$(apt list --upgradable 2>/dev/null | awk '
        index($1, "/") && $4 == "[upgradable" {
            name = $1; sub(/\/.*/, "", name)
            from = $1; sub(/^[^\/]*\//, "", from)
            old = $6; sub(/\]$/, "", old)
            print name "\t" old "\t" $2 "\t" (from ~ /[Ss]ecurity/ ? "yes" : "no") "\t" from
        }' | sort)
    report apt "$rows"
    held=$(apt-mark showhold 2>/dev/null | paste -sd' ' -)
    [ -z "$held" ] || echo "Held back by an administrator, and so never upgraded: $held"
    exit 0
fi

tool=""
if command -v dnf >/dev/null 2>&1; then
    tool="dnf"
elif command -v yum >/dev/null 2>&1; then
    tool="yum"
fi
if [ -n "$tool" ]; then
    # --- RHEL family ---------------------------------------------------------------------------------------
    # -C keeps the package manager to the lists it has: without it, it would fetch new ones.
    newest_of <<EOF
$(find /var/cache/dnf /var/cache/libdnf5 /var/cache/yum -maxdepth 4 -name 'repomd.xml' 2>/dev/null)
EOF
    echo "== Updates waiting to be installed ($tool) =="
    listing=$("$tool" -C -q check-update 2>/dev/null)
    status=$?
    # 0: nothing to upgrade. 100: there are updates. Anything else: it could not tell, as without lists.
    if [ "$lists_age" -lt 0 ] || { [ "$status" -ne 0 ] && [ "$status" -ne 100 ]; }; then
        echo "This computer has no package lists that $tool can use without fetching them, so it does not know of any"
        echo "update. They are fetched when $tool next runs; this script does not do that."
        echo
        echo "Result: the updates cannot be counted: this computer has no usable package lists yet."
        exit 0
    fi
    echo "Package lists last refreshed: $lists_when. This script does not refresh them."
    echo
    # A line reads "openssl-libs.x86_64   1:3.5.1-4.el9   baseos". The list ends where the packages that replace
    # others begin ("Obsoleting Packages").
    parse() {
        awk '
            /^Obsoleting/ { exit }
            NF == 3 && $1 ~ /\./ && $2 ~ /^[0-9]/ { print $1 "\t" $2 "\t" $3 }'
    }
    updates=$(printf '%s\n' "$listing" | parse)
    # The same question, asked for security updates only; repositories without that information give none.
    security=$("$tool" -C -q --security check-update 2>/dev/null | parse | cut -f 1)
    rows=$(printf '%s\n' "$updates" | awk -F '\t' -v security="$security" '
        BEGIN { n = split(security, names, "\n"); for (i = 1; i <= n; i++) if (names[i] != "") is_security[names[i]] = 1 }
        NF == 3 { print $1 "\t" "\t" $2 "\t" ($1 in is_security ? "yes" : "no") "\t" $3 }' | sort)
    # The installed version of each, asked of rpm in one go.
    if [ -n "$rows" ]; then
        installed=$(printf '%s\n' "$rows" | cut -f 1 | xargs -r rpm -q --qf '%{NAME}.%{ARCH}\t%|EPOCH?{%{EPOCH}:}:{}|%{VERSION}-%{RELEASE}\n' 2>/dev/null)
        rows=$(printf '%s\n' "$rows" | awk -F '\t' -v installed="$installed" '
            BEGIN { n = split(installed, lines, "\n"); for (i = 1; i <= n; i++) { split(lines[i], part, "\t"); if (!(part[1] in have)) have[part[1]] = part[2] } }
            { print $1 "\t" ($1 in have ? have[$1] : "-") "\t" $3 "\t" $4 "\t" $5 }')
    fi
    report "$tool" "$rows"
    exit 0
fi

echo "Result: this computer has neither apt nor dnf nor yum; this script reads only their package lists."
exit 0
