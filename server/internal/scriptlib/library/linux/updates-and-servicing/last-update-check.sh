#!/usr/bin/env bash
# Shows when packages were last upgraded on this computer and fails when that is longer ago than the limit.
#
# EasyRMM built-in script linux.updates.last-update-check. Read-only.
# Exit code 0: packages were upgraded within the limit, or the system was installed within it.
# Exit code 1: the last upgrade is older than the limit, or there is no record of one.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

max_days=45
while [ $# -gt 0 ]; do
    case "$1" in
        --max-days)
            max_days="${2:-}"
            shift 2 || { echo "The option --max-days needs a value." >&2; exit 2; }
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$max_days" in
    '' | *[!0-9]*) echo "--max-days must be a whole number from 1 to 365." >&2; exit 2 ;;
esac
if [ "${#max_days}" -gt 4 ] || [ "$((10#$max_days))" -lt 1 ] || [ "$((10#$max_days))" -gt 365 ]; then
    echo "--max-days must be a whole number from 1 to 365." >&2
    exit 2
fi
max_days=$((10#$max_days))

now=$(date +%s)

# Prints a log file and the older files that were rotated out of it (name.1, name.2.gz, ...).
read_rotated() {
    local file
    for file in "$1" "$1".[0-9]*; do
        [ -r "$file" ] || continue
        case "$file" in
            *.gz) gzip -dc -- "$file" 2>/dev/null ;;
            *.xz) command -v xz >/dev/null 2>&1 && xz -dc -- "$file" 2>/dev/null ;;
            *.bz2) command -v bzip2 >/dev/null 2>&1 && bzip2 -dc -- "$file" 2>/dev/null ;;
            *) cat -- "$file" 2>/dev/null ;;
        esac
    done
}

# What the two branches below work out:
source=""          # where the record comes from
last=""            # "YYYY-MM-DD HH:MM" of the last upgrade, "" when there is none on record
runs=""            # the last upgrades, one line each
first=""           # "YYYY-MM-DD HH:MM" where the record begins

if command -v dpkg-query >/dev/null 2>&1 && [ -n "$(dpkg-query -W -f '${Package}\n' 2>/dev/null | head -n 1)" ]; then
    # --- Debian and Ubuntu: dpkg's log has a line for every package it upgrades -----------------------------
    #   2026-12-02 06:03:11 upgrade zip:amd64 3.0-15 3.0-15.1
    source="dpkg's log (/var/log/dpkg.log and the files rotated out of it)"
    record=$(read_rotated /var/log/dpkg.log | awk '$1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ { print $1, substr($2, 1, 5), $3, $4, $5, $6 }')
    first=$(printf '%s\n' "$record" | awk 'NF { print $1, $2 }' | sort | head -n 1)
    # A package put in again at the same version is not an upgrade.
    upgrades=$(printf '%s\n' "$record" | awk '$3 == "upgrade" && $5 != $6 { print $1, $2 }' | sort -r)
    last=$(printf '%s\n' "$upgrades" | head -n 1)
    # The days on which packages were upgraded, with how many, newest first.
    runs=$(printf '%s\n' "$upgrades" | awk 'NF { count[$1]++ } END { for (day in count) print day "  packages upgraded: " count[day] }' | sort -r | head -n 8)
elif command -v rpm >/dev/null 2>&1; then
    # --- RHEL family: the package manager keeps a history of its runs ---------------------------------------
    #   ID | Command line | Date and time    | Action(s) | Altered
    #    7 | upgrade -y   | 2026-12-02 06:21 | I, U      |   12
    # An action is spelled out (Upgrade, or Update on older systems) or, with several, cut to letters (I, U).
    tool=""
    if command -v dnf >/dev/null 2>&1; then
        tool="dnf"
    elif command -v yum >/dev/null 2>&1; then
        tool="yum"
    fi
    if [ -n "$tool" ]; then
        source="$tool history"
        record=$("$tool" history list 2>/dev/null | awk -F '|' '
            {
                at = 0
                for (i = 1; i <= NF; i++) if ($i ~ /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]/) { at = i; break }
                if (!at || at == NF) next
                when = $at; gsub(/^ +| +$/, "", when)
                actions = $(at + 1); gsub(/^ +| +$/, "", actions)
                altered = $NF; gsub(/^ +| +$/, "", altered); sub(/ .*/, "", altered)
                upgrade = (actions ~ /Upgrade|Update/ || actions ~ /(^|, )U(,|$)/) ? "U" : "-"
                print when "|" upgrade "|" altered
            }')
        first=$(printf '%s\n' "$record" | awk -F '|' 'NF { print $1 }' | sort | head -n 1)
        last=$(printf '%s\n' "$record" | awk -F '|' '$2 == "U" { print $1 }' | sort -r | head -n 1)
        runs=$(printf '%s\n' "$record" | awk -F '|' '$2 == "U" { print $1 "  packages changed in that run: " $3 }' | sort -r | head -n 8)
    fi
    if [ -z "$first" ]; then
        # No history to read (as with dnf 5, whose list is laid out differently): the rpm database still knows
        # when each package was put in, though not whether that was an upgrade.
        source="the rpm database (which cannot tell an upgrade from a first installation)"
        stamps=$(rpm -qa --qf '%{INSTALLTIME}\n' 2>/dev/null | sort -n)
        oldest=$(printf '%s\n' "$stamps" | head -n 1)
        newest=$(printf '%s\n' "$stamps" | tail -n 1)
        if [ -n "$newest" ]; then
            first=$(date -d "@$oldest" '+%Y-%m-%d %H:%M')
            # Only a package that arrived well after the system was installed counts as an upgrade.
            if [ $((newest - oldest)) -gt 86400 ]; then
                last=$(date -d "@$newest" '+%Y-%m-%d %H:%M')
            fi
        fi
    fi
else
    echo "Result: this computer has neither dpkg nor rpm; this script reads only their records."
    exit 0
fi

echo "== Last package upgrade =="
echo "Read from: $source."
echo "The record begins: ${first:-nowhere, it is empty}"
if [ -n "$last" ]; then
    last_epoch=$(date -d "$last" +%s)
    age=$(((now - last_epoch) / 86400))
    echo "Last upgrade:      $last ($age days ago)"
else
    echo "Last upgrade:      none on record"
fi
echo "Limit:             $max_days days"
if [ -n "$runs" ]; then
    echo
    echo "The last upgrades:"
    printf '%s\n' "$runs" | sed 's/^/    /'
fi
echo

if [ -n "$last" ]; then
    if [ "$age" -gt "$max_days" ]; then
        echo "Result: packages were last upgraded $age days ago ($last), longer ago than the limit of $max_days days."
        exit 1
    fi
    echo "Result: packages were last upgraded $age days ago ($last), within the limit of $max_days days."
    exit 0
fi
if [ -z "$first" ]; then
    echo "Result: there is no record of package changes on this computer, so it cannot be said when it was last upgraded."
    exit 1
fi
# No upgrade on record: fine while the record is younger than the limit, which is a system installed recently.
first_age=$(((now - $(date -d "$first" +%s)) / 86400))
if [ "$first_age" -gt "$max_days" ]; then
    echo "Result: no package was upgraded in the $first_age days the record goes back, longer than the limit of $max_days days."
    exit 1
fi
echo "Result: no package has been upgraded yet, but the record begins only $first_age days ago ($first), within the limit of $max_days days."
exit 0
