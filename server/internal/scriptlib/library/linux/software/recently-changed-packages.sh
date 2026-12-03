#!/usr/bin/env bash
# Lists the packages that were installed, upgraded or removed in the last days, from the package manager's own records.
#
# EasyRMM built-in script linux.software.recently-changed. Read-only.
# Exit code 0: the records were read (whatever they hold), or this computer has neither dpkg nor rpm.
# Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

days=30
while [ $# -gt 0 ]; do
    case "$1" in
        --days)
            days="${2:-}"
            shift 2 || { echo "The option --days needs a value." >&2; exit 2; }
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done
case "$days" in
    '' | *[!0-9]*) echo "--days must be a whole number from 1 to 365." >&2; exit 2 ;;
esac
if [ "${#days}" -gt 4 ] || [ "$((10#$days))" -lt 1 ] || [ "$((10#$days))" -gt 365 ]; then
    echo "--days must be a whole number from 1 to 365." >&2
    exit 2
fi
days=$((10#$days))
span="$days days"
[ "$days" -ne 1 ] || span="day"

max_rows=300
since=$(date -d "-$days days" '+%Y-%m-%d %H:%M:%S')
since_epoch=$(date -d "-$days days" +%s)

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

# Prints one section: its rows cut to the limit under a heading row, and how many more there are.
section() {
    local rows="$1" header="$2" limit="${3:-$max_rows}" count
    count=$(printf '%s\n' "$rows" | grep -c .)
    printf '%s\n%s\n' "$header" "$(printf '%s\n' "$rows" | head -n "$limit")" | print_table
    [ "$count" -le "$limit" ] || echo "... and $((count - limit)) more that are not listed."
}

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

# The system's own package manager is the one whose database holds packages: a computer can have both programs.
if command -v dpkg-query >/dev/null 2>&1 && [ -n "$(dpkg-query -W -f '${Package}\n' 2>/dev/null | head -n 1)" ]; then
    # --- Debian and Ubuntu: dpkg writes every change to /var/log/dpkg.log -----------------------------------
    # A line reads "2026-12-02 09:26:26 install ufw:all <none> 0.36.2-9": time, action, package, version
    # before, version after. Only the actions that change what is installed are kept.
    if [ ! -r /var/log/dpkg.log ] && ! ls /var/log/dpkg.log.* >/dev/null 2>&1; then
        echo "Result: dpkg's log (/var/log/dpkg.log) is not there, so there is no record of package changes to read."
        exit 0
    fi
    changes=$(read_rotated /var/log/dpkg.log | awk -v since="$since" '
        ($3 == "install" || $3 == "upgrade" || $3 == "remove" || $3 == "purge") && $1 " " $2 >= since {
            action = $3
            if (action == "install") action = "installed"
            else if (action == "upgrade") action = ($5 == $6 ? "reinstalled" : "upgraded")
            else if (action == "remove") action = "removed"
            else action = "purged"
            before = ($5 == "<none>" ? "-" : $5)
            after = ($6 == "<none>" ? "-" : $6)
            print $1 " " substr($2, 1, 5) "\t" action "\t" $4 "\t" before "\t" after
        }' | sort -r)
    count_of() { printf '%s\n' "$changes" | awk -F '\t' -v action="$1" '$2 == action' | wc -l; }
    installed=$(count_of installed)
    upgraded=$(count_of upgraded)
    # A purge is a removal that also takes the configuration files; apt logs it as a removal and then a purge, so
    # packages are counted here, not lines.
    removed=$(printf '%s\n' "$changes" | awk -F '\t' '$2 == "removed" || $2 == "purged" { seen[$3] = 1 } END { n = 0; for (p in seen) n++; print n }')
    purged=$(printf '%s\n' "$changes" | awk -F '\t' '$2 == "purged" { seen[$3] = 1 } END { n = 0; for (p in seen) n++; print n }')

    echo "== Package changes in the last $span (dpkg's log) =="
    echo "Since $since."
    echo
    if [ -z "$changes" ]; then
        echo "None."
    else
        section "$changes" "$(printf 'When\tWhat\tPackage\tVersion before\tVersion after')"
    fi
    echo

    # apt's own record says which command asked for the changes, and who ran it.
    runs=$(read_rotated /var/log/apt/history.log | awk -v since="$since" '
        function flush() {
            if (start != "" && start >= since) {
                if (length(command) > 110) command = substr(command, 1, 107) "..."
                print start "\t" (by == "" ? "-" : by) "\t" (command == "" ? "-" : command)
            }
            start = ""; command = ""; by = ""
        }
        /^Start-Date:/ { flush(); start = $2 " " substr($3, 1, 5); next }
        /^Commandline:/ { command = $0; sub(/^Commandline: */, "", command); next }
        /^Requested-By:/ { by = $2; next }
        END { flush() }' | sort -r)
    if [ -n "$runs" ]; then
        echo "== Runs of apt in that time =="
        section "$runs" "$(printf 'When\tAsked for by\tCommand')" 30
        echo
    fi

    if [ -z "$changes" ]; then
        echo "Result: no package was installed, upgraded or removed in the last $span."
    else
        with_configuration=""
        [ "$purged" -eq 0 ] || with_configuration=" (of which $purged with their configuration files)"
        echo "Result: in the last $span, packages installed: $installed, upgraded: $upgraded, removed: $removed$with_configuration."
    fi
    exit 0
fi

if command -v rpm >/dev/null 2>&1; then
    # --- RHEL family: the rpm database knows when each installed package was put there ----------------------
    # An upgrade puts a new package in, so installs and upgrades look the same here. (strftime is in the awk of
    # every system that uses rpm.)
    arrived=$(rpm -qa --qf '%{INSTALLTIME}\t%{NAME}\t%|EPOCH?{%{EPOCH}:}:{}|%{VERSION}-%{RELEASE}\t%{ARCH}\n' 2>/dev/null |
        awk -F '\t' -v since="$since_epoch" '$1 + 0 >= since + 0 && $2 != "gpg-pubkey"' | sort -t "$(printf '\t')" -k1,1nr -k2,2 |
        awk -F '\t' '{ print strftime("%Y-%m-%d %H:%M", $1) "\t" $2 "\t" $3 "\t" $4 }')
    arrived_count=$(printf '%s\n' "$arrived" | grep -c .)

    echo "== Packages installed or upgraded in the last $span (rpm database) =="
    echo "Since $since."
    echo
    if [ -z "$arrived" ]; then
        echo "None."
    else
        section "$arrived" "$(printf 'When\tPackage\tVersion\tArchitecture')"
    fi
    echo

    # dnf's log names what was removed: "2026-12-02T09:38:18+0000 SUBDEBUG Erase: rsyslog-8.2604.0-4.el9.x86_64".
    gone=$(read_rotated /var/log/dnf.rpm.log | awk -v since="${since% *}T${since#* }" '
        $2 == "SUBDEBUG" && ($3 == "Erase:" || $3 == "Erased:") && substr($1, 1, 19) >= since {
            print substr($1, 1, 10) " " substr($1, 12, 5) "\t" $4
        }' | sort -r)
    gone_count=$(printf '%s\n' "$gone" | grep -c .)
    if [ -n "$gone" ]; then
        echo "== Packages removed in that time (dnf's log) =="
        section "$gone" "$(printf 'When\tPackage')"
        echo
    fi

    # The package manager's own list of what it was asked to do.
    tool=""
    if command -v dnf >/dev/null 2>&1; then
        tool="dnf"
    elif command -v yum >/dev/null 2>&1; then
        tool="yum"
    fi
    if [ -n "$tool" ]; then
        listing=$("$tool" history list 2>/dev/null)
        history=$(printf '%s\n' "$listing" | awk -v since="$(printf '%s' "$since" | cut -c1-16)" '
            match($0, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]/) && substr($0, RSTART, 16) >= since {
                sub(/[ \t]+$/, "")
                print
            }')
        if [ -n "$history" ]; then
            echo "== Runs of $tool in that time ($tool history) =="
            # The tool's own heading line, then the runs, newest first as it lists them.
            printf '%s\n' "$listing" | awk '/^ *ID / { sub(/[ \t]+$/, ""); print; exit }'
            printf '%s\n' "$history" | awk -v max=30 'NR <= max { print } END { if (NR > max) print "... and " NR - max " more that are not listed." }'
            echo
        fi
    fi

    if [ -z "$arrived" ] && [ -z "$gone" ]; then
        echo "Result: no package was installed, upgraded or removed in the last $span."
    else
        echo "Result: in the last $span, packages installed or upgraded: $arrived_count, removed: $gone_count."
    fi
    exit 0
fi

echo "Result: this computer has neither dpkg nor rpm; this script reads only their records."
exit 0
