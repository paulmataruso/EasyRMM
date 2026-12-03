#!/usr/bin/env bash
# Lists the failed SSH sign-ins of the last hours, grouped by user and source address.
#
# EasyRMM built-in script linux.users.failed-sign-ins. Read-only.
# Exit code 0: the log was read (whatever it holds), or this computer has no SSH server.
# Exit code 1: no log could be read. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

hours=24
top=20
while [ $# -gt 0 ]; do
    case "$1" in
        --hours)
            hours="${2:-}"
            shift 2 || { echo "The option --hours needs a value." >&2; exit 2; }
            ;;
        --top)
            top="${2:-}"
            shift 2 || { echo "The option --top needs a value." >&2; exit 2; }
            ;;
        *)
            echo "Unknown argument: $1" >&2
            exit 2
            ;;
    esac
done

# Whether $1 is a whole number from $2 to $3.
in_range() {
    case "$1" in
        '' | *[!0-9]*) return 1 ;;
    esac
    [ "${#1}" -le 6 ] && [ "$((10#$1))" -ge "$2" ] && [ "$((10#$1))" -le "$3" ]
}
in_range "$hours" 1 720 || { echo "--hours must be a whole number from 1 to 720." >&2; exit 2; }
in_range "$top" 1 100 || { echo "--top must be a whole number from 1 to 100." >&2; exit 2; }
hours=$((10#$hours))
top=$((10#$top))
span="$hours hours"
[ "$hours" -ne 1 ] || span="hour"

separator=$(printf '\037')

# Prints rows whose fields are separated by the unit separator (octal 037) as a table with aligned columns.
print_table() {
    awk -F '\037' '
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

# Is there an SSH server at all?
server="no"
if command -v sshd >/dev/null 2>&1 || [ -x /usr/sbin/sshd ]; then
    server="yes"
fi
if [ "$server" = "no" ]; then
    echo "Result: this computer has no SSH server (sshd is not installed), so there are no SSH sign-ins to report."
    exit 0
fi

since=$(date -d "-$hours hours" '+%Y-%m-%d %H:%M:%S')

# Reads the SSH server's log lines on standard input and prints one row for each user and address:
# count, user, address, time of the last one, note. Then one line "TOTALS failed pairs nameless".
#
# What counts as a failed sign-in, each counted once:
#   "Failed <method> for [invalid user] <user> from <address> port ..."   one refused password (or other method)
#   "Connection closed by|Connection reset by|Disconnected from|Disconnecting authenticating user|invalid user
#    <user> <address> port ... [preauth]"   a connection that named a user and ended without signing in, where
#    no "Failed" line was written for it (a key that was refused is not logged in any other way)
#   "Invalid user <user> from <address> port ..."   where neither of the above followed
# A connection that ended before it named a user is not a sign-in; those are only counted ("nameless").
# The server writes one process number for each connection, which is how the lines of one are told together.
summarize() {
    awk -v sep="$separator" -v from_file="$1" -v cutoff="$2" -v now_key="$3" '
        function month_number(name) { return sprintf("%02d", (index("JanFebMarAprMayJunJulAugSepOctNovDec", name) + 2) / 3) }
        function words(first, last,    i, text) {
            text = ""
            for (i = first; i <= last; i++) text = text (text == "" ? "" : " ") $i
            return text
        }
        function failure(user, address, stamp, unknown,    key) {
            if (user == "") user = "(none)"
            key = user sep address
            count[key]++
            if (stamp > last[key]) last[key] = stamp
            if (unknown) no_account[key] = 1
            total++
        }
        {
            k = 0
            for (i = 2; i <= 6 && i <= NF; i++) if ($i ~ /^sshd(-session)?(\[[0-9]+\])?:$/) { k = i; break }
            if (!k) next
            if ($1 ~ /^[0-9][0-9][0-9][0-9]-/) {
                stamp = substr($1, 1, 10) " " substr($1, 12, 5)
                if (from_file && substr($1, 1, 10) " " substr($1, 12, 8) < cutoff) next
            } else {
                # The older form of a log file: "Dec  2 09:02:23", without a year.
                # Compared as month, day and time; a span that crosses the new year wraps around.
                line_key = month_number($1) "-" sprintf("%02d", $2) " " $3
                if (from_file) {
                    low = substr(cutoff, 6)
                    if (low <= now_key) { if (line_key < low || line_key > now_key) next }
                    else if (line_key < low && line_key > now_key) next
                }
                stamp = substr(line_key, 1, 11)
            }
            pid = $k
            w = k + 1

            if ($w == "Failed" && $(w + 2) == "for") {
                unknown = ($(w + 3) == "invalid" && $(w + 4) == "user")
                u = unknown ? w + 5 : w + 3
                f = 0
                for (i = NF - 2; i >= u; i--) if ($i == "from" && $(i + 2) == "port") { f = i; break }
                if (!f) next
                failure(words(u, f - 1), $(f + 1), stamp, unknown)
                failed[pid] = 1
                delete pending[pid]
                next
            }
            if ($w == "Invalid" && $(w + 1) == "user") {
                f = 0
                for (i = NF - 1; i >= w + 2; i--) if ($i == "from") { f = i; break }
                if (!f) next
                pending[pid] = words(w + 2, f - 1) sep $(f + 1)
                pending_at[pid] = stamp
                next
            }
            s = 0
            if ($w == "Connection" && ($(w + 1) == "closed" || $(w + 1) == "reset") && $(w + 2) == "by") s = w + 3
            else if ($w == "Disconnected" && $(w + 1) == "from") s = w + 2
            else if ($w == "Disconnecting") s = w + 1
            if (!s) next
            if ($0 !~ /\[preauth\]$/) next
            if (($s == "authenticating" || $s == "invalid") && $(s + 1) == "user") {
                p = 0
                for (i = s + 3; i <= NF; i++) if ($i == "port") { p = i; break }
                if (p && !(pid in failed)) failure(words(s + 2, p - 2), $(p - 1), stamp, $s == "invalid")
            } else if (!(pid in failed) && !(pid in pending)) {
                nameless++
            }
            delete failed[pid]
            delete pending[pid]
        }
        END {
            for (pid in pending) {
                split(pending[pid], part, sep)
                failure(part[1], part[2], pending_at[pid], 1)
            }
            pairs = 0
            for (key in count) {
                pairs++
                print count[key] sep key sep last[key] sep (key in no_account ? "no such account" : "")
            }
            print "TOTALS" sep total + 0 sep pairs sep nameless + 0
        }'
}

source=""
summary=""
if command -v journalctl >/dev/null 2>&1 && [ -n "$(journalctl --no-pager -q -n 1 2>/dev/null)" ]; then
    source="the journal"
    summary=$(journalctl --no-pager -q -o short-iso --since "$since" -t sshd -t sshd-session 2>/dev/null | summarize "" "" "")
else
    # No journal: the file the system log writes sign-ins to, with the one before it.
    for file in /var/log/auth.log /var/log/secure; do
        [ -r "$file" ] || continue
        source="$file"
        summary=$(
            {
                [ -r "$file.1" ] && cat "$file.1"
                cat "$file"
            } 2>/dev/null | summarize 1 "$since" "$(date '+%m-%d %H:%M:%S')"
        )
        break
    done
fi

if [ -z "$source" ]; then
    echo "Result: this computer has neither a journal nor a sign-in log (/var/log/auth.log, /var/log/secure) to read."
    exit 1
fi

totals=$(printf '%s\n' "$summary" | grep "^TOTALS$separator")
total=$(printf '%s\n' "$totals" | cut -d "$separator" -f 2)
pairs=$(printf '%s\n' "$totals" | cut -d "$separator" -f 3)
nameless=$(printf '%s\n' "$totals" | cut -d "$separator" -f 4)
total=${total:-0}
pairs=${pairs:-0}
nameless=${nameless:-0}
rows=$(printf '%s\n' "$summary" | grep -v "^TOTALS$separator" | sort -t "$separator" -k1,1nr -k4,4r)

running="running"
if command -v systemctl >/dev/null 2>&1; then
    if ! systemctl is-active --quiet ssh.service sshd.service ssh.socket sshd.socket 2>/dev/null; then
        running="not running"
    fi
elif ! pgrep -x sshd >/dev/null 2>&1; then
    running="not running"
fi

echo "== Failed SSH sign-ins in the last $span =="
echo "Read from $source, since $since. The SSH server is $running."
echo
if [ "$total" -eq 0 ]; then
    echo "None."
else
    printf '%s\n' "Count${separator}User${separator}From${separator}Last${separator}Note
$(printf '%s\n' "$rows" | head -n "$top")" | print_table
    [ "$pairs" -le "$top" ] || echo "... and $((pairs - top)) more pairs of user and address, each with fewer."
    echo
    echo "== Addresses with the most failures =="
    printf '%s\n' "$rows" | awk -F '\037' -v sep="$separator" '
        { by[$3] += $1; names[$3] = names[$3] (names[$3] == "" ? "" : ",") $2 }
        END { for (address in by) { n = split(names[address], unused, ","); print by[address] sep address sep n } }' |
        sort -t "$separator" -k1,1nr | head -n 5 | {
        printf '%s\n' "Count${separator}From${separator}Users tried"
        cat
    } | print_table
fi
echo
if [ "$nameless" -gt 0 ]; then
    echo "Connections that ended before they named a user (port scans and the like), not counted: $nameless."
    echo
fi

if [ "$total" -eq 0 ]; then
    echo "Result: no failed SSH sign-in in the last $span."
    exit 0
fi
worst=$(printf '%s\n' "$rows" | awk -F '\037' '{ by[$3] += $1 } END { for (a in by) if (by[a] > most) { most = by[a]; top = a } print top " (" most ")" }')
addresses=$(printf '%s\n' "$rows" | cut -d "$separator" -f 3 | sort -u | wc -l)
if [ "$total" -eq 1 ]; then
    echo "Result: 1 failed SSH sign-in in the last $span, from $worst."
elif [ "$addresses" -eq 1 ]; then
    echo "Result: $total failed SSH sign-ins in the last $span, all from $worst."
else
    echo "Result: $total failed SSH sign-ins in the last $span, from $addresses addresses; the most from $worst."
fi
exit 0
