#!/usr/bin/env bash
# Lists the processes that use the most processor time right now and those that use the most memory, with the load and the memory in use.
#
# EasyRMM built-in script linux.services.top-processes. Read-only. It watches the processes for two seconds.
# Exit code 0 always. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

top=15
while [ $# -gt 0 ]; do
    case "$1" in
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
case "$top" in
    '' | *[!0-9]*) echo "--top must be a whole number from 1 to 50." >&2; exit 2 ;;
esac
if [ "${#top}" -gt 3 ] || [ "$((10#$top))" -lt 1 ] || [ "$((10#$top))" -gt 50 ]; then
    echo "--top must be a whole number from 1 to 50." >&2
    exit 2
fi
top=$((10#$top))

seconds=2
ticks=$(getconf CLK_TCK 2>/dev/null) || ticks=100
processors=$(getconf _NPROCESSORS_ONLN 2>/dev/null) || processors=1

# Prints rows whose fields are separated by tabs as a table with aligned columns; the columns named in $1 (by
# number, such as "1 3") are numbers and stand to the right.
print_table() {
    awk -F '\t' -v right="$1" '
        BEGIN { n = split(right, list, " "); for (i = 1; i <= n; i++) numeric[list[i]] = 1 }
        {
            rows[NR] = $0
            for (i = 1; i <= NF; i++) if (length($i) > width[i]) width[i] = length($i)
        }
        END {
            for (r = 1; r <= NR; r++) {
                count = split(rows[r], cell, FS)
                line = ""
                for (i = 1; i <= count; i++) line = line sprintf((i in numeric ? "%" : "%-") width[i] "s", cell[i]) (i < count ? "  " : "")
                sub(/ +$/, "", line)
                print line
            }
        }'
}

# What is known of one process besides its numbers: its user, the program it runs and the service or session it
# belongs to. The program is named without its arguments: a command line can hold passwords.
describe() {
    local pid="$1" user program unit
    user=$(stat -c %U "/proc/$pid" 2>/dev/null) || user="?"
    # A process of a container can run as a user this computer has no name for.
    [ "$user" != "UNKNOWN" ] || user="uid $(stat -c %u "/proc/$pid" 2>/dev/null)"
    program=$(readlink "/proc/$pid/exe" 2>/dev/null) || program=""
    [ -n "$program" ] || program="[$(cat "/proc/$pid/comm" 2>/dev/null)]"
    # The last .service or .scope of the process's control group, as systemd sorts processes.
    unit=$(awk -F '/' '{ for (i = NF; i > 0; i--) if ($i ~ /\.(service|scope)$/) { print $i; exit } }' "/proc/$pid/cgroup" 2>/dev/null)
    case "$unit" in
        docker-*.scope) unit="container ${unit:7:12}" ;;
        libpod-*.scope) unit="container ${unit:7:12}" ;;
    esac
    printf '%s\t%s\t%s' "$user" "${program% (deleted)}" "${unit:--}"
}

# --- The processor: two looks at every process's used time, $seconds seconds apart ---------------------------------
# A line of /proc/<pid>/stat reads "pid (name) state ...", with the time used in user and in system mode as its
# 14th and 15th fields, in ticks. The name can hold spaces and brackets, so the fields are counted from its end.
snapshot() {
    cat /proc/[0-9]*/stat 2>/dev/null | awk '
        {
            pid = $1
            rest = $0
            sub(/^.*\) /, "", rest)
            split(rest, field, " ")
            print pid, field[12] + field[13]
        }'
}
total_line() { awk '$1 == "cpu" { idle = $5 + $6; total = 0; for (i = 2; i <= 9; i++) total += $i; print total, idle, $6 }' /proc/stat; }

first_at=$(date +%s.%N)
first=$(snapshot)
first_total=$(total_line)
sleep "$seconds"
second_at=$(date +%s.%N)
second=$(snapshot)
second_total=$(total_line)
# The time that really passed between the two looks, which is a little more than the sleep.
elapsed=$(awk -v a="$first_at" -v b="$second_at" -v fallback="$seconds" 'BEGIN { d = b - a; printf "%.3f", (d > 0 ? d : fallback) }')

busiest=$(printf '%s\n---\n%s\n' "$first" "$second" | awk -v ticks="$ticks" -v seconds="$elapsed" '
    $1 == "---" { later = 1; next }
    !later { before[$1] = $2; next }
    ($1 in before) && $2 > before[$1] { printf "%.1f\t%s\n", ($2 - before[$1]) / ticks / seconds * 100, $1 }' | sort -t "$(printf '\t')" -k1,1nr | head -n "$top")

# Busy is the share of all processors' time that was not idle; time spent waiting for disks is told apart.
busy=$(printf '%s %s\n' "$first_total" "$second_total" | awk '{
    total = $4 - $1; idle = $5 - $2; wait = $6 - $3
    if (total <= 0) { print "unknown"; exit }
    printf "%.0f%% busy and %.0f%% waiting for disks", (total - idle) / total * 100, wait / total * 100 }')

# --- Load and memory, a line each ---------------------------------------------------------------------------
read -r load1 load5 load15 _ </proc/loadavg
memory=$(awk '
    $1 == "MemTotal:" { total = $2 }
    $1 == "MemAvailable:" { available = $2 }
    $1 == "SwapTotal:" { swap = $2 }
    $1 == "SwapFree:" { swap_free = $2 }
    END {
        printf "%.1f of %.1f GiB in use (%.0f%%), %.1f GiB available", (total - available) / 1048576, total / 1048576, (total > 0 ? (total - available) / total * 100 : 0), available / 1048576
        if (swap > 0) printf "; swap: %.1f of %.1f GiB in use", (swap - swap_free) / 1048576, swap / 1048576
        else printf "; no swap"
    }' /proc/meminfo)

echo "== Load and memory =="
echo "Load:      $load1 $load5 $load15 (over the last 1, 5 and 15 minutes) on $processors processors"
echo "Processor: $busy, over the $seconds seconds watched"
echo "Memory:    $memory"
echo

echo "== Most processor time in the $seconds seconds watched =="
echo "100% is one processor fully used; this computer has $processors."
if [ -z "$busiest" ]; then
    echo "No process used any processor time."
else
    {
        printf 'CPU %%\tPID\tUser\tProgram\tService or session\n'
        while IFS="$(printf '\t')" read -r percent pid; do
            [ -n "$pid" ] || continue
            [ -d "/proc/$pid" ] || continue
            printf '%s\t%s\t%s\n' "$percent" "$pid" "$(describe "$pid")"
        done <<EOF
$busiest
EOF
    } | print_table "1 2"
fi
echo

echo "== Most memory =="
echo "Memory is what the process holds in RAM itself (resident); what it shares with others is counted for each."
{
    printf 'Memory MiB\tPID\tUser\tProgram\tService or session\n'
    ps -eo rss=,pid= --sort=-rss 2>/dev/null | head -n "$top" | while read -r rss pid; do
        [ -n "$pid" ] || continue
        [ "$rss" -gt 0 ] 2>/dev/null || continue
        printf '%s\t%s\t%s\n' "$(awk -v kib="$rss" 'BEGIN { printf "%.1f", kib / 1024 }')" "$pid" "$(describe "$pid")"
    done
} | print_table "1 2"
echo

top_percent=$(printf '%s\n' "$busiest" | head -n 1 | cut -f 1)
top_pid=$(printf '%s\n' "$busiest" | head -n 1 | cut -f 2)
if [ -n "$top_pid" ] && [ -d "/proc/$top_pid" ]; then
    top_name=$(describe "$top_pid" | cut -f 2)
    echo "Result: load $load1 on $processors processors, processor $busy; the busiest process is ${top_name##*/} (PID $top_pid) at ${top_percent}% of one processor."
else
    echo "Result: load $load1 on $processors processors, processor $busy; no process stood out in the $seconds seconds watched."
fi
exit 0
