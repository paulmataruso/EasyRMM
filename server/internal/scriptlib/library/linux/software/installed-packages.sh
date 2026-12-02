#!/usr/bin/env bash
# Lists the installed packages with their version and architecture, all of them or those whose name contains a text.
#
# EasyRMM built-in script linux.software.installed-packages. Read-only.
# Exit code 0: the packages were listed, or this computer has neither dpkg nor rpm.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

name=""
filtered="no"
while [ $# -gt 0 ]; do
    case "$1" in
        --name)
            [ $# -ge 2 ] || { echo "The option --name needs a value." >&2; exit 2; }
            name="$2"
            filtered="yes"
            shift 2
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
if [ "$filtered" = "yes" ]; then
    # Package names are made of these characters; anything else cannot match and is likely a slip.
    case "$name" in
        '' | *[!A-Za-z0-9.+_:-]*)
            echo "--name takes part of a package name: letters, digits and . + _ : - only." >&2
            exit 2
            ;;
    esac
    if [ "${#name}" -gt 100 ]; then
        echo "--name is too long: at most 100 characters." >&2
        exit 2
    fi
fi

# Without a filter the list is cut, so that a run's output stays readable; with one it is cut much later.
max_rows=500
[ "$filtered" = "no" ] || max_rows=2000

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

# Keeps the rows whose first field contains the text, whatever the case; all rows without a filter. The text is
# compared as plain text, not as a pattern.
matching() {
    awk -F '\t' -v text="$name" 'BEGIN { text = tolower(text) } text == "" || index(tolower($1), text)'
}

# Prints one section: its rows cut to the limit under a heading row, and how many more there are.
section() {
    local rows="$1" header="$2" count
    count=$(printf '%s\n' "$rows" | grep -c .)
    printf '%s\n%s\n' "$header" "$(printf '%s\n' "$rows" | head -n "$max_rows")" | print_table
    [ "$count" -le "$max_rows" ] || echo "... and $((count - max_rows)) more that are not listed."
}

# The system's own package manager: dpkg on Debian and Ubuntu, rpm on the RHEL family. A computer can have both
# programs; the one whose database holds packages is the one in use.
manager=""
all=""
if command -v dpkg-query >/dev/null 2>&1; then
    # Only packages that are fully installed ("ii"), not those removed with their configuration left behind.
    all=$(dpkg-query -W -f '${db:Status-Abbrev}\t${Package}\t${Version}\t${Architecture}\n' 2>/dev/null |
        awk -F '\t' '$1 ~ /^ii/ { print $2 "\t" $3 "\t" $4 }' | sort -t "$(printf '\t')" -k1,1 -k3,3)
    [ -z "$all" ] || manager="dpkg"
fi
if [ -z "$manager" ] && command -v rpm >/dev/null 2>&1; then
    # gpg-pubkey entries are the signing keys rpm trusts, not software.
    all=$(rpm -qa --qf '%{NAME}\t%|EPOCH?{%{EPOCH}:}:{}|%{VERSION}-%{RELEASE}\t%{ARCH}\n' 2>/dev/null |
        awk -F '\t' '$1 != "gpg-pubkey"' | sort -t "$(printf '\t')" -k1,1 -k3,3)
    [ -z "$all" ] || manager="rpm"
fi
if [ -z "$manager" ]; then
    echo "Result: this computer has neither dpkg nor rpm with installed packages; this script lists only those."
    exit 0
fi

total=$(printf '%s\n' "$all" | grep -c .)
found=$(printf '%s\n' "$all" | matching)
found_count=$(printf '%s\n' "$found" | grep -c .)

if [ "$filtered" = "yes" ]; then
    echo "== Installed packages with \"$name\" in the name ($manager) =="
else
    echo "== Installed packages ($manager) =="
fi
if [ "$found_count" -eq 0 ]; then
    echo "None."
else
    section "$found" "$(printf 'Name\tVersion\tArchitecture')"
fi
echo

# Software that comes as snaps or Flatpaks is not in the package database; list it where those are in use.
extra=""
if command -v snap >/dev/null 2>&1; then
    # "snap list" prints: Name Version Rev Tracking Publisher Notes.
    snaps=$(snap list 2>/dev/null | awk 'NR > 1 { print $1 "\t" $2 "\t" $3 "\t" $5 }' | matching)
    if [ -n "$snaps" ]; then
        echo "== Snap packages =="
        section "$snaps" "$(printf 'Name\tVersion\tRevision\tPublisher')"
        echo
        extra="; also snap packages: $(printf '%s\n' "$snaps" | grep -c .)"
    fi
fi
if command -v flatpak >/dev/null 2>&1; then
    flatpaks=$(flatpak list --system --columns=application,version,branch,arch 2>/dev/null | awk -F '\t' 'NF >= 1 && $1 != "" { print $1 "\t" $2 "\t" $3 "\t" $4 }' | matching)
    if [ -n "$flatpaks" ]; then
        echo "== Flatpak packages (installed for all users) =="
        section "$flatpaks" "$(printf 'Application\tVersion\tBranch\tArchitecture')"
        echo
        if [ -n "$extra" ]; then
            extra="$extra, and Flatpak packages: $(printf '%s\n' "$flatpaks" | grep -c .)"
        else
            extra="; also Flatpak packages: $(printf '%s\n' "$flatpaks" | grep -c .)"
        fi
    fi
fi

if [ "$filtered" = "yes" ]; then
    echo "Result: $found_count of $total installed packages ($manager) have \"$name\" in their name$extra."
elif [ "$total" -gt "$max_rows" ]; then
    echo "Result: $total packages are installed ($manager), of which the first $max_rows by name are listed$extra."
else
    echo "Result: $total packages are installed ($manager)$extra."
fi
exit 0
