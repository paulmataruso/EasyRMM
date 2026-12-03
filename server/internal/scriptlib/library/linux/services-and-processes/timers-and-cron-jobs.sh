#!/usr/bin/env bash
# Lists what the computer runs on a schedule: systemd timers, the system's cron jobs and every user's crontab.
#
# EasyRMM built-in script linux.services.timers-and-cron. Read-only.
# Exit code 0 always. Exit code 2: the arguments were not understood.
set -u
export LC_ALL=C

if [ $# -gt 0 ]; then
    echo "Unknown argument: $1" >&2
    exit 2
fi

max_rows=200
tab=$(printf '\t')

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

# --- systemd timers ------------------------------------------------------------------------------------------
timer_count=0
echo "== systemd timers =="
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    # A line of "systemctl list-timers" reads: next (a date, or - or n/a), time left, last, time passed, the timer,
    # what it starts. The dates are found by their shape; the last two words are the timer and what it starts.
    timers=$(systemctl list-timers --all --no-legend --no-pager 2>/dev/null | awk '
        NF >= 2 && $(NF - 1) ~ /\.timer$/ {
            line = $0
            found = 0
            while (match(line, /[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9] [0-9][0-9]:[0-9][0-9]/)) {
                when[++found] = substr(line, RSTART, RLENGTH)
                line = substr(line, RSTART + RLENGTH)
            }
            next_run = "-"; last_run = "-"
            if ($1 ~ /^(-|n\/a)$/) { if (found >= 1) last_run = when[1] }
            else { if (found >= 1) next_run = when[1]; if (found >= 2) last_run = when[2] }
            print $(NF - 1) "\t" next_run "\t" last_run "\t" $NF
        }' | sort)
    timer_count=$(printf '%s\n' "$timers" | grep -c .)
    if [ "$timer_count" -eq 0 ]; then
        echo "None."
    else
        printf 'Timer\tNext\tLast\tStarts\n%s\n' "$(printf '%s\n' "$timers" | head -n "$max_rows")" | print_table
        [ "$timer_count" -le "$max_rows" ] || echo "... and $((timer_count - max_rows)) more timers that are not listed."
        echo
        echo "A timer without a next time is switched off, or waits for something other than the clock."
    fi
else
    echo "This computer does not use systemd."
fi
echo

# --- cron ----------------------------------------------------------------------------------------------------
# A job line is "minute hour day month weekday [user] command", or "@daily [user] command" and the like. Lines
# that set a variable (NAME=value) and comments are not jobs. System files name the user; a user's own crontab
# does not.
jobs_of() {
    # $1: the file. $2: "system" when the line names the user. $3: the user, for a user's crontab.
    awk -v kind="$2" -v owner="$3" -v file="$1" '
        /^[ \t]*#/ || /^[ \t]*$/ { next }
        /^[ \t]*[A-Za-z_][A-Za-z0-9_]*[ \t]*=/ { next }
        {
            first = ($1 ~ /^@/) ? 2 : 6
            if (NF < first) next
            schedule = ($1 ~ /^@/) ? $1 : $1 " " $2 " " $3 " " $4 " " $5
            user = owner
            if (kind == "system") { user = $first; first++ }
            command = ""
            for (i = first; i <= NF; i++) command = command (command == "" ? "" : " ") $i
            if (length(command) > 160) command = substr(command, 1, 157) "..."
            print file "\t" schedule "\t" user "\t" command
        }' "$1" 2>/dev/null
}

cron_service="not installed"
if command -v systemctl >/dev/null 2>&1 && [ -d /run/systemd/system ]; then
    for unit in cron.service crond.service cronie.service; do
        state=$(systemctl is-active "$unit" 2>/dev/null)
        if [ "$(systemctl show "$unit" -p LoadState 2>/dev/null)" = "LoadState=loaded" ]; then
            cron_service="$unit is $state"
            break
        fi
    done
elif pgrep -x cron >/dev/null 2>&1 || pgrep -x crond >/dev/null 2>&1; then
    cron_service="running"
fi

system_jobs=""
if [ -r /etc/crontab ]; then
    system_jobs=$(jobs_of /etc/crontab system "")
fi
for file in /etc/cron.d/*; do
    [ -f "$file" ] || continue
    # cron itself leaves out files with a dot or a tilde in the name (package leftovers such as .dpkg-old).
    case "${file##*/}" in
        *.* | *~) continue ;;
    esac
    more=$(jobs_of "$file" system "")
    [ -z "$more" ] || system_jobs="${system_jobs:+$system_jobs
}$more"
done
system_count=$(printf '%s\n' "$system_jobs" | grep -c .)

echo "== Cron: the system's jobs =="
if [ "$cron_service" = "not installed" ]; then
    echo "No cron service was found (cron.service or crond.service). Unless another program reads these files, the"
    echo "jobs listed below do not run."
else
    echo "The cron service: $cron_service."
fi
echo
if [ "$system_count" -eq 0 ]; then
    echo "No job in /etc/crontab or /etc/cron.d."
else
    printf 'File\tSchedule\tRuns as\tCommand\n%s\n' "$(printf '%s\n' "$system_jobs" | head -n "$max_rows")" | print_table
    [ "$system_count" -le "$max_rows" ] || echo "... and $((system_count - max_rows)) more jobs that are not listed."
fi
echo
# Scripts that cron (or anacron) runs once an hour, a day, a week and a month.
for period in hourly daily weekly monthly; do
    names=""
    for file in "/etc/cron.$period"/*; do
        if [ -f "$file" ] && [ -x "$file" ]; then
            names="${names:+$names, }${file##*/}"
        fi
    done
    printf '%-20s %s\n' "/etc/cron.$period:" "${names:-nothing}"
done
echo

# Every user's own crontab: cron keeps them in one folder, a file for each user.
user_jobs=""
crontab_count=0
for folder in /var/spool/cron/crontabs /var/spool/cron; do
    [ -d "$folder" ] || continue
    for file in "$folder"/*; do
        [ -f "$file" ] || continue
        more=$(jobs_of "$file" user "${file##*/}")
        [ -n "$more" ] || continue
        crontab_count=$((crontab_count + 1))
        user_jobs="${user_jobs:+$user_jobs
}$more"
    done
done
user_count=$(printf '%s\n' "$user_jobs" | grep -c .)

echo "== Cron: the users' own crontabs =="
if [ "$user_count" -eq 0 ]; then
    echo "No user has a crontab with a job in it."
else
    printf 'User\tSchedule\tCommand\n%s\n' "$(printf '%s\n' "$user_jobs" | head -n "$max_rows" | cut -d "$tab" -f 2-)" |
        awk -F '\t' 'NR == 1 { print; next } { print $2 "\t" $1 "\t" $3 }' | print_table
    [ "$user_count" -le "$max_rows" ] || echo "... and $((user_count - max_rows)) more jobs that are not listed."
fi
echo

echo "Result: scheduled on this computer: systemd timers: $timer_count, system cron jobs: $system_count, cron jobs of users: $user_count (crontabs with jobs: $crontab_count)."
exit 0
